import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// A log with colored levels that double as filters and counts, problems
/// grouped by source, insights, search, Clear (⌘K), live follow, problem
/// navigation (⌘G / ⇧⌘G), and copy or export. Put it in a page or window and
/// give it a title:
///
///     LogViewer(model: model.log, options: .init(insightsTitle: "What SMAPI is telling you"))
///         .navigationTitle("SMAPI Log")
public struct LogViewer: View {
    @Bindable private var model: LogViewerModel
    private let options: LogViewerOptions
    @State private var insightsExpanded = true
    @State private var programmaticScrollCount = 0

    public init(model: LogViewerModel, options: LogViewerOptions = LogViewerOptions()) {
        _model = Bindable(model)
        self.options = options
    }

    public var body: some View {
        content
            .navigationSubtitle(model.fileURL?.lastPathComponent ?? "")
            .searchable(text: $model.filter.query, placement: .toolbar, prompt: Text("Search log", bundle: .module))
            .toolbar { toolbar }
            .modifier(InspectorModifier(model: model, options: options))
            .task(id: model.fileURL) {
                if model.fileSource != nil { await model.watch() }
            }
            .task(id: model.viewKey) { await model.updateDisplay(debounced: true) }
            .onAppear { model.isShown = true }
            .onDisappear { model.isShown = false }
    }

    @ViewBuilder
    private var content: some View {
        if model.hasLog {
            let displayed = model.displayed
            let entries = displayed?.entries ?? []
            let summary = displayed?.summary ?? LogSummary(entries: [])
            let totalCount = displayed?.totalCount ?? 0
            let hiddenCount = displayed?.hiddenCount ?? 0
            VStack(spacing: 0) {
                if let banner = options.banner { banner(model.bannerDocument) }
                InsightsPanel(insights: model.headerInsights, title: options.insightsTitle, expanded: $insightsExpanded,
                              actions: options.insightActions, showSource: { model.filter.source = $0 })
                LogViewerHeader(model: model, metadata: model.headerMetadata, truncated: model.isTruncated,
                                summary: summary, shownCount: entries.count, totalCount: totalCount,
                                hiddenCount: hiddenCount, headerAccessory: options.headerAccessory)
                Divider()
                entryList(entries: entries, totalCount: totalCount, hasDisplayed: displayed != nil)
            }
        } else {
            ContentUnavailableView {
                Label(options.emptyTitle, systemImage: "doc.text.magnifyingglass")
            } description: {
                Text(model.loadError ?? options.emptyMessage)
            } actions: {
                if let emptyActions = options.emptyActions { emptyActions() }
                if model.fileSource != nil {
                    Button(String(localized: "Open Log File…", bundle: .module), action: chooseFile)
                }
            }
        }
    }

    // MARK: Messages

    private func entryList(entries: [LogEntry], totalCount: Int, hasDisplayed: Bool) -> some View {
        let latestID = model.newestFirst ? entries.first?.id : entries.last?.id
        return ScrollViewReader { proxy in
            List(entries, selection: $model.selection) { entry in
                LogRow(entry: entry, sourceColor: options.sourceColor(entry.source)) { model.filter.source = $0 }
                    .listRowBackground(entry.isProblem ? entry.level.color.opacity(0.08) : Color.clear)
                    .id(entry.id)
                    .onAppear { model.rowAppeared(entry.id) }
                    .onDisappear {
                        guard programmaticScrollCount == 0 else { return }
                        Task { await model.rowDisappeared(entry.id) }
                    }
            }
            .listStyle(.plain)
            .onCopyCommand {
                let text = model.selectionText
                return text.isEmpty ? [] : [NSItemProvider(object: text as NSString)]
            }
            .contextMenu(forSelectionType: LogEntry.ID.self) { ids in
                let single = ids.count == 1 ? ids.first.flatMap { id in entries.first { $0.id == id } } : nil
                Button(String(localized: "Copy", bundle: .module)) {
                    copyEntries(entries, matching: ids)
                }
                if let source = single?.source, !source.isEmpty {
                    Button(String(localized: "Show Only \(source)", bundle: .module)) { model.filter.source = source }
                }
                if let detail = single?.detail, !detail.isEmpty {
                    Button(String(localized: "Copy Details", bundle: .module)) { copy(detail) }
                }
            } primaryAction: { _ in
                if options.entryInspector != nil { model.showInspector = true }
            }
            .overlay {
                if hasDisplayed, entries.isEmpty {
                    if totalCount == 0, model.clearMark != nil {
                        ContentUnavailableView(String(localized: "Log Cleared", bundle: .module), systemImage: "clear",
                                               description: Text("New messages appear here as they're logged.", bundle: .module))
                    } else if !model.filter.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        ContentUnavailableView.search(text: model.filter.query)
                    } else {
                        ContentUnavailableView(String(localized: "No Matching Messages", bundle: .module),
                                               systemImage: "line.3.horizontal.decrease.circle")
                    }
                }
            }
            .overlay(alignment: model.newestFirst ? .topTrailing : .bottomTrailing) {
                if !entries.isEmpty, (!model.followLive || !model.isLatestVisible) {
                    Button {
                        model.followLive = true
                        scrollToLatest(proxy: proxy, latestID: latestID)
                    } label: {
                        Label(String(localized: "Jump to Latest", bundle: .module),
                              systemImage: model.newestFirst ? "arrow.up.to.line" : "arrow.down.to.line")
                            .font(.callout.weight(.medium))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(.regularMaterial, in: Capsule())
                            .overlay(Capsule().strokeBorder(.separator, lineWidth: 0.5))
                    }
                    .buttonStyle(.plain)
                    .shadow(radius: 3, y: 1)
                    .padding(12)
                    .help(String(localized: "Scroll to the newest messages and resume Follow Live", bundle: .module))
                }
            }
            .onAppear {
                // Back on the page: the rows are there already, so latestID doesn't change.
                if model.followLive { scrollToLatest(proxy: proxy, latestID: latestID) }
            }
            .onChange(of: latestID) {
                guard model.followLive else { return }
                scrollToLatest(proxy: proxy, latestID: latestID)
            }
            .onChange(of: model.followLive) { _, isFollowing in
                if isFollowing {
                    scrollToLatest(proxy: proxy, latestID: latestID)
                }
            }
            .onChange(of: model.scrollRequest) { _, request in
                guard let request else { return }
                performProgrammaticScroll {
                    proxy.scrollTo(request.entryID, anchor: .center)
                }
            }
        }
    }

    private func scrollToLatest(proxy: ScrollViewProxy, latestID: LogEntry.ID?) {
        guard let latestID else { return }
        model.isLatestVisible = true
        let anchor: UnitPoint = model.newestFirst ? .top : .bottom
        performProgrammaticScroll { proxy.scrollTo(latestID, anchor: anchor) }
        // Again once the list has the new rows and knows their heights: before that, it stops short.
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(100))
            guard model.followLive, model.latestShownID == latestID else { return }
            performProgrammaticScroll { proxy.scrollTo(latestID, anchor: anchor) }
        }
    }

    private func performProgrammaticScroll(_ action: () -> Void) {
        programmaticScrollCount += 1
        action()
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            programmaticScrollCount = max(0, programmaticScrollCount - 1)
        }
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if let file = model.fileSource {
                Menu {
                    ForEach(file.files, id: \.self) { named in
                        Button(named.title) { model.fileURL = named.url }
                            .disabled(!model.fileExists(named.url))
                    }
                    let sessions = model.sessions
                    if !sessions.isEmpty {
                        Divider()
                        Section(String(localized: "Earlier Sessions", bundle: .module)) {
                            ForEach(sessions.prefix(15), id: \.self) { url in
                                Button(url.deletingPathExtension().lastPathComponent) { model.fileURL = url }
                            }
                        }
                    }
                    Divider()
                    Button(String(localized: "Open Log File…", bundle: .module), action: chooseFile)
                    if let folder = file.folder {
                        Button(String(localized: "Open Logs Folder", bundle: .module)) { NSWorkspace.shared.open(folder) }
                    }
                } label: {
                    Label(String(localized: "Log File", bundle: .module), systemImage: "doc.text")
                }
                .help(String(localized: "Choose which log to show", bundle: .module))
            }

            ControlGroup {
                Button {
                    model.jumpToPreviousProblem()
                } label: {
                    Label(String(localized: "Previous Problem", bundle: .module), systemImage: "chevron.up")
                }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .help(String(localized: "Jump to the previous warning or error (⇧⌘G)", bundle: .module))
                .disabled(!(model.displayed?.hasProblems ?? false))

                Button {
                    model.jumpToNextProblem()
                } label: {
                    Label(String(localized: "Next Problem", bundle: .module), systemImage: "chevron.down")
                }
                .keyboardShortcut("g", modifiers: .command)
                .help(String(localized: "Jump to the next warning or error (⌘G)", bundle: .module))
                .disabled(!(model.displayed?.hasProblems ?? false))
            }

            Toggle(isOn: $model.followLive) {
                Label(String(localized: "Follow Live", bundle: .module), systemImage: "arrow.down.to.line")
            }
            .help(String(localized: "Show new messages as they're logged, and scroll to them", bundle: .module))

            Button {
                model.clear()
            } label: {
                Label(String(localized: "Clear", bundle: .module), systemImage: "clear")
            }
            .keyboardShortcut("k")
            .help(String(localized: "Hide everything logged so far and show only new messages (⌘K). The log file isn't changed.", bundle: .module))
            .disabled(!model.hasEntriesForClear)

            if model.fileSource != nil {
                Button {
                    Task { await model.reload(force: true) }
                } label: {
                    Label(String(localized: "Reload", bundle: .module), systemImage: "arrow.clockwise")
                }
                .keyboardShortcut("r")
                .help(String(localized: "Read the log file again (⌘R)", bundle: .module))
            }

            Menu {
                Button(String(localized: "Copy Shown Messages", bundle: .module)) {
                    let entries = model.displayed?.entries ?? []
                    copyEntries(entries)
                }
                .keyboardShortcut("c", modifiers: [.command, .shift])
                if let url = logFileURL {
                    Button(String(localized: "Copy Log File", bundle: .module)) { copyFile(url) }
                    Button(String(localized: "Export Log…", bundle: .module)) { export(url) }
                    Button(String(localized: "Show in Finder", bundle: .module)) {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                }
                if !options.shareActions.isEmpty {
                    Divider()
                    ForEach(options.shareActions.indices, id: \.self) { index in
                        let action = options.shareActions[index]
                        Button(action.title) {
                            let entries = model.displayed?.entries ?? []
                            Task {
                                let text = await Task.detached { LogDocument.text(of: entries) }.value
                                action.action(text)
                            }
                        }
                    }
                }
            } label: {
                Label(String(localized: "Share", bundle: .module), systemImage: "square.and.arrow.up")
            }
            .help(String(localized: "Copy, export, or show the log file", bundle: .module))
            .disabled(!model.hasLog)
        }
        if let title = options.inspectorTitle, options.inspector != nil || options.entryInspector != nil {
            ToolbarItem {
                Toggle(isOn: $model.showInspector) {
                    Label(title, systemImage: "sidebar.trailing")
                }
                .help(title)
            }
        }
    }

    /// The file behind the log: the one shown, or the store's.
    private var logFileURL: URL? {
        switch model.source {
        case .file: model.fileURL
        case .store(let store): store.fileURL
        }
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.plainText, .log]
        panel.directoryURL = model.fileSource?.folder
        panel.showsHiddenFiles = true
        if panel.runModal() == .OK, let url = panel.url { model.fileURL = url }
    }

    private func export(_ url: URL) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = url.lastPathComponent
        panel.allowedContentTypes = [.plainText, .log]
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        let store = model.logStore
        Task {
            do {
                try await Task.detached {
                    store?.flushFile()
                    try LogFiles.export(url, to: destination)
                }.value
            } catch {
                NSAlert(error: error).runModal()
            }
        }
    }

    /// The file's text (its end when it's bigger than the viewer reads), read
    /// off the main actor; text that isn't UTF-8 is copied with its odd bytes replaced.
    private func copyFile(_ url: URL) {
        let maxBytes = model.fileSource?.maxBytes ?? 8 << 20
        let store = model.logStore
        Task {
            do {
                let (text, _) = try await Task.detached {
                    store?.flushFile()
                    return try LogFiles.readTail(of: url, maxBytes: maxBytes)
                }.value
                copy(text)
            } catch {
                NSAlert(error: error).runModal()
            }
        }
    }

    private func copyEntries(_ entries: [LogEntry], matching ids: Set<LogEntry.ID>? = nil) {
        Task {
            let text = await Task.detached {
                let target = ids.map { set in entries.filter { set.contains($0.id) } } ?? entries
                return LogDocument.text(of: target)
            }.value
            copy(text)
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

private struct InspectorModifier: ViewModifier {
    @Bindable var model: LogViewerModel
    let options: LogViewerOptions

    @ViewBuilder
    func body(content: Content) -> some View {
        if let entryInspector = options.entryInspector {
            content.inspector(isPresented: $model.showInspector) {
                entryInspector(model.selectedEntries, model.document ?? LogDocument())
                    .inspectorColumnWidth(min: 240, ideal: 320, max: 480)
            }
        } else if let inspector = options.inspector {
            content.inspector(isPresented: $model.showInspector) {
                inspector(model.document ?? LogDocument())
                    .inspectorColumnWidth(min: 240, ideal: 320, max: 480)
            }
        } else {
            content
        }
    }
}
