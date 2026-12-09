import Foundation

/// What the viewer shows: levels, one source, a search, repeats folded.
public struct LogFilter: Hashable, Sendable {
    public var levels: Set<LogLevel>
    public var source: String?
    public var query: String
    /// Folds the same message logged again and again into one line, "×12".
    public var collapseRepeats: Bool
    /// With Hide Repeats on, a message below Warning that the whole log
    /// repeats more than this many times is hidden, even between other
    /// messages. Nil folds runs only. Set by the app, not the person.
    public var repeatLimit: Int?

    public init(levels: Set<LogLevel> = Set(LogLevel.allCases).subtracting([.trace]),
                source: String? = nil, query: String = "", collapseRepeats: Bool = false,
                repeatLimit: Int? = nil) {
        self.levels = levels
        self.source = source
        self.query = query
        self.collapseRepeats = collapseRepeats
        self.repeatLimit = repeatLimit
    }

    public func apply(to entries: [LogEntry]) -> [LogEntry] {
        let query = query.trimmingCharacters(in: .whitespaces)
        let noisy = collapseRepeats ? repeatLimit.map { Self.noisyMessages(in: entries, over: $0) } ?? [] : []
        let shown = entries.filter { entry in
            levels.contains(entry.level)
                && (noisy.isEmpty || entry.isProblem || !noisy.contains(entry.message))
                && (source == nil || entry.source == source)
                && (query.isEmpty || entry.message.localizedCaseInsensitiveContains(query)
                    || entry.source.localizedCaseInsensitiveContains(query)
                    || entry.detail?.localizedCaseInsensitiveContains(query) == true)
        }
        return collapseRepeats ? Self.collapsingRepeats(shown) : shown
    }

    /// Whether this filter hides messages `base` shows, by level, source or
    /// search. Hide Repeats doesn't count: it hides no message, it folds them.
    public func narrows(_ base: LogFilter) -> Bool {
        source != nil || !query.trimmingCharacters(in: .whitespaces).isEmpty || !base.levels.isSubset(of: levels)
    }

    /// `base`'s levels, any source, no search; Hide Repeats stays as it is.
    public func reset(to base: LogFilter) -> LogFilter {
        var filter = base
        filter.source = nil
        filter.query = ""
        filter.collapseRepeats = collapseRepeats
        return filter
    }

    /// Messages below Warning that `entries` holds more than `limit` times, anywhere.
    public static func noisyMessages(in entries: [LogEntry], over limit: Int) -> Set<String> {
        var counts: [String: Int] = [:]
        for entry in entries where !entry.isProblem { counts[entry.message, default: 0] += entry.repeats }
        return Set(counts.filter { $0.value > limit }.keys)
    }

    /// Consecutive entries with the same level, source and message become one.
    public static func collapsingRepeats(_ entries: [LogEntry]) -> [LogEntry] {
        var result: [LogEntry] = []
        result.reserveCapacity(entries.count)
        for entry in entries {
            if let last = result.last, last.level == entry.level, last.source == entry.source, last.message == entry.message {
                result[result.count - 1].repeats += entry.repeats
            } else {
                result.append(entry)
            }
        }
        return result
    }
}

/// Counts and problems for the viewer's header, computed once per change of the log.
public struct LogSummary: Sendable {
    public struct Problem: Hashable, Sendable {
        /// The entries' source, "" for messages without one: what the filter matches.
        public var source: String
        public var worst: LogLevel
        public var count: Int

        /// The name to show: the source, or "—" for messages without one.
        public var title: String { source.isEmpty ? "—" : source }
    }

    public var counts: [LogLevel: Int]
    /// Warnings and worse grouped by source, worst and most frequent first.
    public var problems: [Problem]
    /// Every source, most messages first.
    public var sources: [String]

    /// True when the problems name at least one source. A log without
    /// sources has only "—", which says no more than the level chips.
    public var problemsHaveSources: Bool { problems.contains { !$0.source.isEmpty } }

    public init(entries: [LogEntry]) {
        var counts: [LogLevel: Int] = [:]
        var problems: [String: (worst: LogLevel, count: Int)] = [:]
        var sources: [String: Int] = [:]
        for entry in entries {
            counts[entry.level, default: 0] += entry.repeats
            sources[entry.source, default: 0] += entry.repeats
            if entry.isProblem {
                let current = problems[entry.source] ?? (entry.level, 0)
                problems[entry.source] = (max(current.worst, entry.level), current.count + entry.repeats)
            }
        }
        self.counts = counts
        self.problems = problems
            .map { Problem(source: $0.key, worst: $0.value.worst, count: $0.value.count) }
            .sorted { ($0.worst, $0.count, $1.title) > ($1.worst, $1.count, $0.title) }
        self.sources = sources.filter { !$0.key.isEmpty }.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.map(\.key)
    }
}

/// "Clear": hides what was logged so far without touching the file. It
/// applies to the same file and session only, so a new session shows in full.
public struct ClearMark: Hashable, Sendable {
    public var file: URL?
    public var session: String?
    /// Entries hidden from a file's log, for a mark made without a `LogFileTail`.
    public var entryCount: Int
    /// For a `LogStore`: entries up to this id are hidden.
    public var lastID: Int?
    public var date: Date
    /// For a file read as a `LogFileTail`: what's before this offset is hidden.
    public var byteOffset: UInt64?
    /// The bytes just before `byteOffset`, to tell the same file from a new session written over it.
    public var precedingBytes: Data?
    /// The file's number on its disk when cleared.
    public var fileID: UInt64?

    public init(file: URL? = nil, session: String? = nil, entryCount: Int = 0, lastID: Int? = nil, date: Date = .now) {
        self.file = file
        self.session = session
        self.entryCount = entryCount
        self.lastID = lastID
        self.date = date
    }

    /// Clears a file at the end of its last complete line. Stays right when
    /// only the end of a big file is read, since it doesn't count entries.
    public init(file: URL?, tail: LogFileTail, date: Date = .now) {
        self.init(file: file, date: date)
        byteOffset = tail.lastLineEnd
        precedingBytes = tail.bytes(before: tail.lastLineEnd, count: 64)
        fileID = tail.fileID
    }

    /// The file's log without what the mark hides, or nil when the mark doesn't
    /// apply (another file, or a new session). `document` is `tail` parsed:
    /// its metadata and insights stay; its entries are those after the mark.
    public func apply(to document: LogDocument, tail: LogFileTail, file: URL?, parser: any LogParser) -> LogDocument? {
        guard let byteOffset else { return apply(to: document, file: file) }
        guard self.file == file, fileID == nil || tail.fileID == nil || fileID == tail.fileID,
              byteOffset <= tail.endOffset
        else { return nil }
        // Cleared before the part read: everything read came after.
        guard let after = tail.bytes(from: byteOffset) else { return document }
        if let precedingBytes, let read = tail.bytes(before: byteOffset, count: precedingBytes.count),
           read != precedingBytes.suffix(read.count) {
            return nil   // other bytes there: a new session written over the file
        }
        var entries = parser.parse(String(decoding: after, as: UTF8.self)).entries
        let base = max(0, document.entries.count - entries.count)
        for index in entries.indices { entries[index].id = base + index }
        var cleared = document
        cleared.entries = entries
        return cleared
    }

    /// The log without what the mark hides, or nil when the mark doesn't apply to it.
    public func apply(to document: LogDocument, file: URL?) -> LogDocument? {
        if let lastID {
            var cleared = document
            cleared.entries = document.entries.filter { $0.id > lastID }
            return cleared
        }
        guard self.file == file, session == document.sessionKey, entryCount <= document.entries.count else { return nil }
        var cleared = document
        cleared.entries = Array(document.entries.dropFirst(entryCount))
        return cleared
    }
}
