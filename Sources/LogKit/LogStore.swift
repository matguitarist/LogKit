import Foundation
import Observation

/// The app's own log: what it did, and what the tools it runs printed.
/// Post from any thread; the viewer shows it live. Kept in memory for this
/// session (the newest `limit` entries) and written to a file that survives
/// a crash and can go along with a bug report.
///
///     static let log = LogStore(fileURL: LogStore.defaultFileURL(app: "Attic"))
///     Self.log.post(.error, "Dolphin quit with code 6", source: "Dolphin")
@Observable
@MainActor
public final class LogStore {
    public private(set) var entries: [LogEntry] = [] {
        didSet { revision &+= 1 }
    }
    /// Facts for the viewer's header ("nginx:1.27", "Up 3 hours").
    public var metadata: [LogMetadata] = [] {
        didSet { revision &+= 1 }
    }
    /// Findings in plain words, shown above the messages.
    public var insights: [LogInsight] = [] {
        didSet { revision &+= 1 }
    }
    /// Grows with every change of `document`: what the viewer caches its rows by.
    public private(set) var revision = 0
    public nonisolated let fileURL: URL?
    public nonisolated let limit: Int

    private var nextID = 0
    /// Set by `endRepeats()`: the next message starts its own entry.
    private var repeatsEnded = false
    private nonisolated let writer: LogFileWriter?
    private nonisolated let inbox = LogInbox()

    /// - Parameters:
    ///   - fileURL: where lines are written, or nil for memory only. Once the
    ///     file passes `maxFileBytes` it becomes `<name>.previous.<ext>` and a new one starts.
    ///   - limit: entries kept in memory; older ones stay in the file only.
    public nonisolated init(fileURL: URL? = nil, maxFileBytes: Int = 5_000_000, limit: Int = 20_000) {
        self.fileURL = fileURL
        self.limit = max(1, limit)
        writer = fileURL.map { LogFileWriter(url: $0, maxBytes: max(0, maxFileBytes)) }
    }

    /// ~/Library/Logs/<app>/<app>.log, where Console.app also finds it.
    public nonisolated static func defaultFileURL(app: String) -> URL {
        URL.libraryDirectory.appending(path: "Logs/\(app)/\(app).log")
    }

    /// Logs from anywhere: the app's code, a background task, a tool's output handler.
    /// Lines arrive in the viewer in batches, so a tool printing hundreds of lines doesn't stall it.
    /// Lines from another day show their date too ("11-05 11:43:53"). `detail` is what's behind the
    /// message, shown by the entry inspector.
    public nonisolated func post(_ level: LogLevel, _ message: String, source: String, date: Date = Date(), detail: String? = nil) {
        writer?.write(date: date, level: level, source: source, message: message, detail: detail)
        if inbox.add(LogInbox.Item(date: date, level: level, source: source, message: message, detail: detail)) {
            Task { @MainActor in self.flush() }
        }
    }

    /// The next message starts its own entry, even when it repeats the last
    /// one. The viewer calls it on Clear, so a repeat doesn't fold into a hidden entry.
    public func endRepeats() {
        repeatsEnded = true
    }

    /// Empties the viewer's copy; the file keeps everything.
    public func clearMemory() {
        entries.removeAll()
    }

    public var document: LogDocument { LogDocument(entries: entries, metadata: metadata, insights: insights) }

    /// Moves any posted lines waiting in the inbox into `entries` immediately.
    public func flush() {
        let items = inbox.take()
        guard !items.isEmpty else { return }
        var updated = entries
        for item in items {
            if !repeatsEnded, let last = updated.last, last.level == item.level, last.source == item.source,
               last.message == item.message, last.detail == item.detail {
                updated[updated.count - 1].repeats += 1
            } else {
                repeatsEnded = false
                nextID += 1
                updated.append(LogEntry(id: nextID, time: Self.clockTime(item.date), level: item.level,
                                        source: item.source, message: item.message, detail: item.detail))
            }
        }
        if updated.count > limit {
            let dropCount = min(updated.count, updated.count - limit + limit / 10)
            updated.removeFirst(dropCount)
        }
        entries = updated
    }

    private nonisolated static let currentCalendar = Calendar.autoupdatingCurrent

    /// "22:14:05", or "11-05 22:14:05" on another day: quick, and the same
    /// in every locale like the log file.
    nonisolated static func clockTime(_ date: Date, now: Date = Date()) -> String {
        let calendar = currentCalendar
        let c = calendar.dateComponents([.month, .day, .hour, .minute, .second], from: date)
        let time = String(format: "%02d:%02d:%02d", c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
        guard !calendar.isDate(date, inSameDayAs: now) else { return time }
        return String(format: "%02d-%02d ", c.month ?? 0, c.day ?? 0) + time
    }
}

/// Lines posted from any thread wait here until the main actor takes them.
final class LogInbox: @unchecked Sendable {
    struct Item: Sendable {
        let date: Date
        let level: LogLevel
        let source: String
        let message: String
        var detail: String? = nil
    }

    private let lock = NSLock()
    private var items: [Item] = []
    private var flushScheduled = false

    /// True when the caller must schedule a flush.
    func add(_ item: Item) -> Bool {
        lock.withLock {
            items.append(item)
            if flushScheduled { return false }
            flushScheduled = true
            return true
        }
    }

    func take() -> [Item] {
        lock.withLock {
            defer { items.removeAll(); flushScheduled = false }
            return items
        }
    }
}

/// Appends lines on its own queue and rotates the file when it grows too big.
/// The same message right after (same level, source and details) is written
/// once, followed by "  (×N)" when the run ends or the file is synced.
final class LogFileWriter: @unchecked Sendable {
    private let url: URL
    private let previousURL: URL
    private let maxBytes: Int
    private let queue = DispatchQueue(label: "LogKit.LogFileWriter", qos: .utility)
    private var handle: FileHandle?
    private var size = 0
    /// The last line written, and how many times it was posted in a row.
    private var last: (level: LogLevel, source: String, message: String, detail: String?)?
    private var repeats = 0
    private var repeatsWritten = 1

    init(url: URL, maxBytes: Int) {
        self.url = url
        self.maxBytes = max(0, maxBytes)
        let name = url.deletingPathExtension().lastPathComponent
        previousURL = url.deletingLastPathComponent().appending(path: "\(name).previous.\(url.pathExtension.isEmpty ? "log" : url.pathExtension)")
    }

    deinit {
        // Queued blocks strongly retain `self`, so no concurrent work runs on `queue` here.
        writeRepeats()
        try? handle?.close()
        handle = nil
    }

    func write(date: Date, level: LogLevel, source: String, message: String, detail: String? = nil) {
        queue.async { [self] in
            if let last, last.level == level, last.source == source, last.message == message, last.detail == detail {
                repeats += 1
                return
            }
            writeRepeats()
            last = (level, source, message, detail)
            repeats = 1
            repeatsWritten = 1
            append(LogKitFormat.line(date: date, level: level, source: source, message: message, detail: detail), allowRotate: true)
        }
    }

    /// Waits until every line posted so far is on disk (tests, and before quitting).
    func sync() { queue.sync { writeRepeats() } }

    /// Flushes any pending repeat count and closes the open file handle.
    func close() {
        queue.sync {
            writeRepeats()
            try? handle?.close()
            handle = nil
        }
    }

    /// "  (×N)" under the last line, when it was posted again since.
    /// Never triggers rotation on its own so a repeat count is never orphaned in a new file.
    private func writeRepeats() {
        guard last != nil, repeats > repeatsWritten else { return }
        append(LogKitFormat.repeatsLine(repeats), allowRotate: false)
        repeatsWritten = repeats
    }

    private func append(_ line: String, allowRotate: Bool) {
        let data = Data((line + "\n").utf8)
        if handle == nil { open() }
        // An empty file stays: rotating it would only replace the previous session with nothing.
        if allowRotate, size > 0, size + data.count > maxBytes { rotate() }
        guard let handle else { return }
        do {
            try handle.write(contentsOf: data)
            size += data.count
        } catch {
            try? handle.close()
            self.handle = nil
            open()
            if let reopened = self.handle {
                do {
                    try reopened.write(contentsOf: data)
                    size += data.count
                } catch {
                    try? reopened.close()
                    self.handle = nil
                }
            }
        }
    }

    private func open() {
        let manager = FileManager.default
        try? manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !manager.fileExists(atPath: url.path(percentEncoded: false)) {
            manager.createFile(atPath: url.path(percentEncoded: false), contents: nil)
        }
        handle = try? FileHandle(forWritingTo: url)
        size = Int((try? handle?.seekToEnd()) ?? 0)
    }

    private func rotate() {
        try? handle?.close()
        handle = nil
        let manager = FileManager.default
        try? manager.removeItem(at: previousURL)
        try? manager.moveItem(at: url, to: previousURL)
        open()
    }
}

extension LogStore {
    /// Waits until every line posted so far is in the file.
    public nonisolated func flushFile() { writer?.sync() }
}
