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
        self.maxBytes = maxBytes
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
            fileDocument = nil
            fileTail = nil
            cleared = nil
            lastModified = nil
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
    private var fileDocument: LogDocument?
    /// The bytes `fileDocument` was parsed from, and where they sit in the file.
    private var fileTail: LogFileTail?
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

    /// The rows and summary the view shows, computed off the main actor by
    /// `updateDisplay()`. A step behind `viewKey` until that's done.
    struct Displayed: Sendable {
        var key: ViewKey
        var entries: [LogEntry]
        var summary: LogSummary
    }
    private(set) var displayed: Displayed?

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

    var viewKey: ViewKey {
        let revision: Int
        switch source {
        case .file: revision = fileRevision
        case .store(let store): revision = store.revision
        }
        return ViewKey(revision: revision, clearMark: clearMark, filter: filter, newestFirst: newestFirst)
    }

    /// Computes the rows and summary for the view off the main actor; the
    /// view runs it whenever `viewKey` changes.
    func updateDisplay() async {
        let key = viewKey
        guard displayed?.key != key else { return }
        let entries: [LogEntry], summary: LogSummary?, hideUpTo: Int?
        switch source {
        case .file:
            entries = cleared?.document.entries ?? []
            summary = cleared?.summary
            hideUpTo = nil
        case .store(let store):
            entries = store.entries
            summary = nil
            hideUpTo = clearMark?.lastID
        }
        let filter = filter, newestFirst = newestFirst
        let result = await Task.detached {
            let kept = hideUpTo.map { last in entries.filter { $0.id > last } } ?? entries
            let shown = filter.apply(to: kept)
            return Displayed(key: key, entries: newestFirst ? shown.reversed() : shown,
                             summary: summary ?? LogSummary(entries: kept))
        }.value
        guard viewKey == key else { return }   // changed meanwhile: the next run takes over
        displayed = result
        shownCache = (key, result.entries)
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
        return LogDocument.text(of: shownEntries.filter { selection.contains($0.id) })
    }

    /// Messages hidden by Clear, for the header.
    public var hiddenCount: Int {
        guard clearMark != nil else { return 0 }
        switch source {
        case .file: return max(0, (fileDocument?.entries.count ?? 0) - (cleared?.document.entries.count ?? 0))
        case .store(let store): return max(0, store.entries.count - (document?.entries.count ?? 0))
        }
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

    /// Hides what was logged so far; new messages still appear. The file isn't changed.
    public func clear() {
        switch source {
        case .file:
            guard let fileTail else { return }
            clearMark = ClearMark(file: fileURL, tail: fileTail)
            Task { await updateCleared() }
        case .store(let store):
            clearMark = ClearMark(lastID: store.entries.last?.id ?? 0)
            store.endRepeats()
        }
    }

    public func showAll() {
        clearMark = nil
        if case .file = source { Task { await updateCleared() } }
    }

    /// Reads the file again; with `force` false, only when it changed.
    public func reload(force: Bool = true) async {
        if force { await refreshFileList() }
        guard let file = fileSource, let url = fileURL else { return }
        guard let modified = LogFiles.modificationDate(of: url) else {
            fileDocument = nil
            fileTail = nil
            cleared = nil
            loadError = nil
            lastModified = nil
            return
        }
        guard force || modified != lastModified else { return }
        let parser = file.parser, maxBytes = file.maxBytes
        do {
            // Following a file reads only what was added since the last read.
            let previous = force ? nil : fileTail.flatMap { $0.url == url && $0.maxBytes == maxBytes ? $0 : nil }
            let (tail, document) = try await Task.detached {
                let tail = try previous?.updated() ?? LogFiles.tail(of: url, maxBytes: maxBytes)
                return (tail, tail.parse(with: parser))
            }.value
            guard url == fileURL else { return }   // another file was picked meanwhile
            fileTail = tail
            fileDocument = document
            lastModified = modified
            loadError = nil
            await updateCleared()
        } catch {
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
        let mark = clearMark, url = fileURL
        cleared = await Task.detached {
            let document = mark?.apply(to: fileDocument, tail: fileTail, file: url, parser: parser) ?? fileDocument
            return (document: document, summary: LogSummary(entries: document.entries))
        }.value
    }
}
