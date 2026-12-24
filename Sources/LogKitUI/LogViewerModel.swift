@_exported import LogKit
import Foundation
import Observation

/// A log file the viewer reads, and the other files it can switch to.
public struct LogFileSource: Sendable {
    public struct NamedFile: Hashable, Sendable {
        public var title: String
        public var url: URL
        public init(_ title: String, url: URL) {
            self.title = title
            self.url = url
        }
    }

    /// "Latest Log", "Crash Log": the first one opens by default.
    public var files: [NamedFile]
    /// Where the app's logs live: earlier sessions are listed from here, and "Open Log File…" starts here.
    public var folder: URL?
    /// Lists only the files whose name starts with this as sessions ("bg3se_").
    public var sessionPrefix: String?
    public var parser: any LogParser
    /// Bigger files show their end only.
    public var maxBytes: Int

    public init(files: [NamedFile], folder: URL? = nil, sessionPrefix: String? = nil,
                parser: any LogParser, maxBytes: Int = 8 << 20) {
        self.files = files
        self.folder = folder
        self.sessionPrefix = sessionPrefix
        self.parser = parser
        self.maxBytes = max(0, maxBytes)
    }
}

/// The viewer's state. The app keeps it (in its app model or a @State), so
/// filters, Clear and the chosen file survive moving between pages.
@Observable
@MainActor
public final class LogViewerModel {
    public enum Source {
        case file(LogFileSource)
        case store(LogStore)
    }

    public let source: Source
    /// The file shown, for a file source.
    public var fileURL: URL? {
        didSet {
            guard fileURL != oldValue else { return }
            // Nothing of the old file may show while the new one loads, or when it can't be read.
            fileLoadRevision &+= 1
            fileDocument = nil
            fileTail = nil
            cleared = nil
            displayed = nil
            shownCache = nil
            lastModified = nil
            lastFileStamp = nil
            loadError = nil
            clearMark = nil
        }
    }
    public var filter = LogFilter()
    /// What "Show All Messages" goes back to. An app that starts with some
    /// levels hidden sets both: `model.filter = start; model.defaultFilter = start`.
    public var defaultFilter = LogFilter()
    /// Reloads as the file changes and scrolls to new messages.
    public var followLive = true
    public var showInspector = false
    /// The rows selected in the list, for Copy and the entry inspector.
    public var selection = Set<LogEntry.ID>()
    /// The selected entries, in log order.
    public var selectedEntries: [LogEntry] {
        guard !selection.isEmpty else { return [] }
        return (document?.entries ?? []).filter { selection.contains($0.id) }
    }
    public private(set) var clearMark: ClearMark?
    public private(set) var loadError: String?
    public private(set) var lastModified: Date?
    private var lastFileStamp: LogFileStamp?
    private var fileDocument: LogDocument?
    /// The bytes `fileDocument` was parsed from, and where they sit in the file.
    private var fileTail: LogFileTail?
    private var fileLoadRevision = 0
    /// The file's log with Clear applied, and its summary, computed off the main actor.
    private var cleared: (document: LogDocument, summary: LogSummary)? {
        didSet { fileRevision &+= 1 }
    }
    private var fileRevision = 0

    /// What the rows depend on: the log's revision, Clear, the filter and the order.
    struct ViewKey: Hashable, Sendable {
        var revision: Int
        var clearMark: ClearMark?
        var filter: LogFilter
        var newestFirst: Bool
    }

    /// The rows, counts and summary the view shows, computed off the main actor by
    /// `updateDisplay()`. A step behind `viewKey` until that's done.
    struct Displayed: Sendable {
        var key: ViewKey
        var entries: [LogEntry]
        var summary: LogSummary
        var totalCount: Int
        var hiddenCount: Int
        var keptEntries: [LogEntry]
        var hasProblems: Bool
        var hasEntries: Bool { totalCount > 0 }
    }
    private(set) var displayed: Displayed?

    struct ScrollRequest: Equatable, Sendable {
        var entryID: LogEntry.ID
        var token: Int
    }
    private(set) var scrollRequest: ScrollRequest?

    /// The viewer is on screen: when it closes, its rows disappear too.
    var isShown = false
    /// The newest message is on screen, so "Jump to Latest" isn't needed.
    var isLatestVisible = true
    @ObservationIgnored private(set) var visibleLatestID: LogEntry.ID?

    /// The newest message among the rows shown.
    var latestShownID: LogEntry.ID? {
        newestFirst ? displayed?.entries.first?.id : displayed?.entries.last?.id
    }

    func rowAppeared(_ id: LogEntry.ID) {
        guard id == latestShownID else { return }
        visibleLatestID = id
        isLatestVisible = true
    }

    /// Scrolling away from the newest message pauses Follow Live. Its row also
    /// disappears when Clear, a filter or a new session changes the rows, and
    /// when the viewer closes: following goes on then.
    func rowDisappeared(_ id: LogEntry.ID) async {
        guard id == latestShownID else { return }
        if visibleLatestID == id { visibleLatestID = nil }
        // Rows go first: the viewer's own onDisappear, or the row coming back, follows.
        try? await Task.sleep(for: .milliseconds(50))
        guard isShown, id == latestShownID, visibleLatestID != id else { return }
        isLatestVisible = false
        followLive = false
    }
    private var scrollToken = 0

    @ObservationIgnored private var shownCache: (key: ViewKey, entries: [LogEntry])?
    /// A store's log with Clear applied, and its summary, by the store's revision and the mark.
    @ObservationIgnored private var storeCache: (revision: Int, mark: ClearMark?, document: LogDocument?, summary: LogSummary)?

    public init(file: LogFileSource) {
        source = .file(file)
        fileURL = file.files.first?.url
    }

    public init(store: LogStore) {
        source = .store(store)
    }

    // MARK: What the viewer shows

    /// True when there is a log to display (without synchronously filtering or summarizing a store).
    var hasLog: Bool {
        switch source {
        case .file: return cleared != nil
        case .store(let store): return !store.entries.isEmpty || clearMark != nil
        }
    }

    /// True when at least one un-cleared entry exists, computed in O(1) on `@MainActor`.
    var hasEntriesForClear: Bool {
        let rev = currentRevision
        if let displayed, displayed.key.revision == rev, displayed.key.clearMark == clearMark {
            return displayed.hasEntries
        }
        switch source {
        case .file:
            return !(cleared?.document.entries.isEmpty ?? true)
        case .store(let store):
            guard let lastID = clearMark?.lastID else { return !store.entries.isEmpty }
            return (store.entries.last?.id ?? 0) > lastID
        }
    }

    var headerMetadata: [LogMetadata] {
        switch source {
        case .file: return cleared?.document.metadata ?? []
        case .store(let store): return store.metadata
        }
    }

    var headerInsights: [LogInsight] {
        switch source {
        case .file: return cleared?.document.insights ?? []
        case .store(let store): return store.insights
        }
    }

    var isTruncated: Bool {
        switch source {
        case .file: return cleared?.document.truncated ?? false
        case .store: return false
        }
    }

    var logStore: LogStore? {
        if case .store(let store) = source { return store }
        return nil
    }

    /// Document assembled from already-computed off-main data for view banners.
    var bannerDocument: LogDocument {
        switch source {
        case .file:
            return cleared?.document ?? LogDocument()
        case .store(let store):
            return LogDocument(entries: displayed?.keptEntries ?? [], metadata: store.metadata, insights: store.insights)
        }
    }

    /// The log with Clear applied, or nil when there's no log yet.
    public var document: LogDocument? {
        switch source {
        case .file: return cleared?.document
        case .store(let store): return storeState(store).document
        }
    }

    public var summary: LogSummary {
        switch source {
        case .file: return cleared?.summary ?? LogSummary(entries: [])
        case .store(let store): return storeState(store).summary
        }
    }

    private func storeState(_ store: LogStore) -> (document: LogDocument?, summary: LogSummary) {
        if let storeCache, storeCache.revision == store.revision, storeCache.mark == clearMark {
            return (storeCache.document, storeCache.summary)
        }
        var document: LogDocument?
        // Nothing logged yet: the viewer shows the app's empty state, not "No Matching Messages".
        if !store.entries.isEmpty || clearMark != nil {
            let whole = store.document
            document = clearMark?.apply(to: whole, file: nil) ?? whole
        }
        let summary = LogSummary(entries: document?.entries ?? [])
        storeCache = (store.revision, clearMark, document, summary)
        return (document, summary)
    }

    private var currentRevision: Int {
        switch source {
        case .file: return fileRevision
        case .store(let store): return store.revision
        }
    }

    var viewKey: ViewKey {
        ViewKey(revision: currentRevision, clearMark: clearMark, filter: filter, newestFirst: newestFirst)
    }

    /// Computes the rows and summary for the view off the main actor; the
    /// view runs it whenever `viewKey` changes.
    func updateDisplay(debounced: Bool = false) async {
        let key = viewKey
        guard displayed?.key != key else { return }
        if debounced,
           let previous = displayed,
           previous.key.revision == key.revision,
           previous.key.clearMark == key.clearMark,
           previous.key.newestFirst == key.newestFirst,
           previous.key.filter.levels == key.filter.levels,
           previous.key.filter.source == key.filter.source,
           previous.key.filter.collapseRepeats == key.filter.collapseRepeats,
           previous.key.filter.repeatLimit == key.filter.repeatLimit,
           previous.key.filter.useRegex == key.filter.useRegex,
           previous.key.filter.query != key.filter.query,
           !key.filter.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, viewKey == key else { return }
        }

        let entries: [LogEntry], summary: LogSummary?, hideUpTo: Int?, rawCount: Int
        switch source {
        case .file:
            entries = cleared?.document.entries ?? []
            summary = cleared?.summary
            hideUpTo = nil
            rawCount = fileDocument?.entries.count ?? entries.count
        case .store(let store):
            entries = store.entries
            summary = nil
            hideUpTo = clearMark?.lastID
            rawCount = entries.count
        }
        let filter = key.filter, newestFirst = key.newestFirst
        let hasClearMark = key.clearMark != nil
        let worker = Task.detached { () -> Displayed? in
            if Task.isCancelled { return nil }
            let kept: [LogEntry]
            if let last = hideUpTo {
                kept = entries.filter { $0.id > last }
            } else {
                kept = entries
            }
            if Task.isCancelled { return nil }
            let shown = filter.apply(to: kept)
            if Task.isCancelled { return nil }
            let ordered = newestFirst ? shown.reversed() : shown
            let computedSummary = summary ?? LogSummary(entries: kept)
            if Task.isCancelled { return nil }
            let hidden = hasClearMark ? max(0, rawCount - kept.count) : 0
            let hasProblems = ordered.contains(where: \.isProblem)
            return Displayed(key: key, entries: ordered, summary: computedSummary,
                             totalCount: kept.count, hiddenCount: hidden,
                             keptEntries: kept, hasProblems: hasProblems)
        }
        let result = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        guard !Task.isCancelled, let result, viewKey == key else { return }
        displayed = result
        shownCache = (key, result.entries)
        if case .store(let store) = source {
            let doc: LogDocument? = (!store.entries.isEmpty || clearMark != nil)
                ? LogDocument(entries: result.keptEntries, metadata: store.metadata, insights: store.insights)
                : nil
            storeCache = (store.revision, clearMark, doc, result.summary)
        }
    }

    /// The newest message at the top, for a log people read from the latest
    /// event back (an activity log). Follow Live then keeps the top in view.
    public var newestFirst = false
    public var shownEntries: [LogEntry] {
        let key = viewKey
        if let shownCache, shownCache.key == key { return shownCache.entries }
        let shown = filter.apply(to: document?.entries ?? [])
        let entries = newestFirst ? shown.reversed() : shown
        shownCache = (key, entries)
        return entries
    }

    /// The selected rows as text, in the order shown: what ⌘C and Copy put on the pasteboard.
    public var selectionText: String {
        guard !selection.isEmpty else { return "" }
        let entries = displayed?.key == viewKey ? displayed!.entries : shownEntries
        return LogDocument.text(of: entries.filter { selection.contains($0.id) })
    }

    /// Messages hidden by Clear, for the header.
    public var hiddenCount: Int {
        guard clearMark != nil else { return 0 }
        let rev = currentRevision
        if let displayed, displayed.key.revision == rev, displayed.key.clearMark == clearMark {
            return displayed.hiddenCount
        }
        switch source {
        case .file: return max(0, (fileDocument?.entries.count ?? 0) - (cleared?.document.entries.count ?? 0))
        case .store(let store): return max(0, store.entries.count - (document?.entries.count ?? 0))
        }
    }

    /// True when at least one problem (`warning`, `error`, or `critical`) is in the shown entries.
    public var hasShownProblems: Bool {
        if let displayed, displayed.key == viewKey { return displayed.hasProblems }
        return shownEntries.contains(where: \.isProblem)
    }

    public var fileSource: LogFileSource? {
        if case .file(let file) = source { return file }
        return nil
    }

    /// Earlier sessions in the logs folder, newest first. Listed when first
    /// asked, then again on each Reload and when the viewer opens, not on every redraw.
    public var sessions: [URL] {
        fileList.sessions
    }

    /// Whether one of the source's named files exists, as of the last listing.
    public func fileExists(_ url: URL) -> Bool {
        fileList.existing.contains(url.standardizedFileURL)
    }

    private var fileListRevision = 0
    @ObservationIgnored private var fileListCache: (sessions: [URL], existing: Set<URL>)?

    private var fileList: (sessions: [URL], existing: Set<URL>) {
        _ = fileListRevision   // observed: a new listing redraws the menu
        if let fileListCache { return fileListCache }
        let list = fileSource.map(Self.listFiles) ?? ([], [])
        fileListCache = list
        return list
    }

    /// Lists the sessions and checks the named files off the main actor.
    func refreshFileList() async {
        guard let file = fileSource else { return }
        fileListCache = await Task.detached { Self.listFiles(file) }.value
        fileListRevision &+= 1
    }

    private nonisolated static func listFiles(_ file: LogFileSource) -> (sessions: [URL], existing: Set<URL>) {
        let manager = FileManager.default
        let existing = Set(file.files.map(\.url.standardizedFileURL)
            .filter { manager.fileExists(atPath: $0.path(percentEncoded: false)) })
        guard let folder = file.folder else { return ([], existing) }
        let named = Set(file.files.map(\.url.standardizedFileURL))
        let sessions = LogFiles.sessions(in: folder, prefix: file.sessionPrefix).filter { !named.contains($0.standardizedFileURL) }
        return (sessions, existing)
    }

    // MARK: Actions

    /// Selects and scrolls to the next warning, error, or critical entry in display order (wrapping around).
    @discardableResult
    public func jumpToNextProblem() -> LogEntry.ID? {
        jumpToProblem(forward: true)
    }

    /// Selects and scrolls to the previous warning, error, or critical entry in display order (wrapping around).
    @discardableResult
    public func jumpToPreviousProblem() -> LogEntry.ID? {
        jumpToProblem(forward: false)
    }

    private func jumpToProblem(forward: Bool) -> LogEntry.ID? {
        let entries = (displayed?.key == viewKey ? displayed?.entries : nil) ?? shownEntries
        let problemIndices = entries.indices.filter { entries[$0].isProblem }
        guard !problemIndices.isEmpty else { return nil }

        let targetIndex: Int
        if forward {
            let anchor = entries.lastIndex { selection.contains($0.id) }
            if let anchor, let next = problemIndices.first(where: { $0 > anchor }) {
                targetIndex = next
            } else {
                targetIndex = problemIndices[0]
            }
        } else {
            let anchor = entries.firstIndex { selection.contains($0.id) }
            if let anchor, let prev = problemIndices.last(where: { $0 < anchor }) {
                targetIndex = prev
            } else {
                targetIndex = problemIndices[problemIndices.count - 1]
            }
        }

        let targetID = entries[targetIndex].id
        selection = [targetID]
        let latestID = newestFirst ? entries.first?.id : entries.last?.id
        if targetID != latestID { followLive = false }
        scrollToken &+= 1
        scrollRequest = ScrollRequest(entryID: targetID, token: scrollToken)
        return targetID
    }

    /// Hides what was logged so far; new messages still appear. The file isn't changed.
    public func clear() {
        switch source {
        case .file:
            guard let fileTail else { return }
            clearMark = ClearMark(file: fileURL, tail: fileTail)
            Task { await updateCleared() }
        case .store(let store):
            // Drain pending inbox items first so pre-clear messages don't arrive with id > lastID.
            store.flush()
            clearMark = ClearMark(lastID: store.entries.last?.id ?? 0)
            store.endRepeats()
        }
    }

    public func showAll() {
        clearMark = nil
        if case .file = source { Task { await updateCleared() } }
    }

    /// Reads the file again; with `force` false, only when it changed (by mtime, size, or file ID).
    public func reload(force: Bool = true) async {
        if force { await refreshFileList() }
        guard let file = fileSource, let url = fileURL else { return }
        let previousStamp = lastFileStamp
        let previousTail = force ? nil : fileTail.flatMap { $0.url == url && $0.maxBytes == file.maxBytes ? $0 : nil }
        let previousDoc = previousTail != nil ? fileDocument : nil
        let parser = file.parser, maxBytes = file.maxBytes

        enum ReloadOutcome: Sendable {
            case missing
            case unchanged
            case loaded(stamp: LogFileStamp, tail: LogFileTail, document: LogDocument)
        }

        do {
            let outcome: ReloadOutcome = try await Task.detached {
                guard let stamp = LogFiles.stamp(of: url) else { return .missing }
                if !force, stamp == previousStamp { return .unchanged }
                if let previousTail {
                    let update = try previousTail.update()
                    let doc = update.parse(with: parser, previous: previousDoc)
                    return .loaded(stamp: stamp, tail: update.tail, document: doc)
                } else {
                    let tail = try LogFiles.tail(of: url, maxBytes: maxBytes)
                    return .loaded(stamp: stamp, tail: tail, document: tail.parse(with: parser))
                }
            }.value

            guard url == fileURL else { return }   // another file was picked meanwhile
            switch outcome {
            case .missing:
                fileLoadRevision &+= 1
                fileDocument = nil
                fileTail = nil
                cleared = nil
                loadError = nil
                lastModified = nil
                lastFileStamp = nil
            case .unchanged:
                return
            case .loaded(let stamp, let tail, let document):
                fileLoadRevision &+= 1
                fileTail = tail
                fileDocument = document
                lastFileStamp = stamp
                lastModified = stamp.modified
                loadError = nil
                await updateCleared()
            }
        } catch {
            guard url == fileURL else { return }
            loadError = error.localizedDescription
        }
    }

    /// Follows the file while the viewer is open: `.task(id: model.fileURL) { await model.watch() }`.
    public func watch(every interval: Duration = .seconds(2)) async {
        await reload(force: true)
        while !Task.isCancelled {
            try? await Task.sleep(for: interval)
            if followLive { await reload(force: false) }
        }
    }

    private func updateCleared() async {
        guard let fileDocument, let fileTail, let parser = fileSource?.parser else { cleared = nil; return }
        let mark = clearMark, url = fileURL, loadRev = fileLoadRevision
        let (document, summary, markExpired) = await Task.detached { () -> (LogDocument, LogSummary, Bool) in
            if let mark {
                if let applied = mark.apply(to: fileDocument, tail: fileTail, file: url, parser: parser) {
                    return (applied, LogSummary(entries: applied.entries), false)
                }
                return (fileDocument, LogSummary(entries: fileDocument.entries), true)
            }
            return (fileDocument, LogSummary(entries: fileDocument.entries), false)
        }.value
        // Guard against rapid Clear -> Show All, file switches, or newer reloads while off-main.
        guard clearMark == mark && fileURL == url && fileLoadRevision == loadRev else { return }
        if markExpired { clearMark = nil }
        cleared = (document: document, summary: summary)
    }
}
