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
    /// When true, `query` is matched as a case-insensitive regular expression
    /// (falling back to literal search if invalid). When false, space-separated
    /// tokens starting with `-` exclude matching entries.
    public var useRegex: Bool

    private static let regexCache = RegexCache()

    public init(levels: Set<LogLevel> = Set(LogLevel.allCases).subtracting([.trace]),
                source: String? = nil, query: String = "", collapseRepeats: Bool = false,
                repeatLimit: Int? = nil, useRegex: Bool = false) {
        self.levels = levels
        self.source = source
        self.query = query
        self.collapseRepeats = collapseRepeats
        self.repeatLimit = repeatLimit
        self.useRegex = useRegex
    }

    /// False only when `useRegex` is enabled and `query` is not a valid regular expression.
    public var isQueryValid: Bool {
        guard useRegex else { return true }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        return Self.regexCache.regex(for: trimmed) != nil
    }

    public func apply(to entries: [LogEntry]) -> [LogEntry] {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matcher = QueryMatcher(query: trimmedQuery, useRegex: useRegex, cache: Self.regexCache)
        let noisy = collapseRepeats ? repeatLimit.map { Self.noisyMessages(in: entries, over: $0, levels: levels) } ?? [] : []
        if Task.isCancelled { return [] }

        var shown: [LogEntry] = []
        shown.reserveCapacity(entries.count)
        for index in entries.indices {
            if index & 1023 == 0, Task.isCancelled { return [] }
            let entry = entries[index]
            guard levels.contains(entry.level) else { continue }
            if !noisy.isEmpty, !entry.isProblem, noisy.contains(entry.message) { continue }
            if let source, entry.source != source { continue }
            if !matcher.matches(entry) { continue }
            shown.append(entry)
        }
        return collapseRepeats ? Self.collapsingRepeats(shown) : shown
    }

    /// Whether this filter hides messages `base` shows, by level, source or
    /// search. Hide Repeats doesn't count: it hides no message, it folds them.
    public func narrows(_ base: LogFilter) -> Bool {
        source != nil || !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !base.levels.isSubset(of: levels)
    }

    /// `base`'s levels, any source, no search; Hide Repeats and search mode stay as they are.
    public func reset(to base: LogFilter) -> LogFilter {
        var filter = base
        filter.source = nil
        filter.query = ""
        filter.collapseRepeats = collapseRepeats
        filter.useRegex = useRegex
        return filter
    }

    /// Messages below Warning that `entries` holds more than `limit` times, anywhere.
    /// When `levels` is provided, only entries matching `levels` are counted.
    public static func noisyMessages(in entries: [LogEntry], over limit: Int, levels: Set<LogLevel>? = nil) -> Set<String> {
        var counts: [String: Int] = [:]
        for index in entries.indices {
            if index & 1023 == 0, Task.isCancelled { return [] }
            let entry = entries[index]
            guard !entry.isProblem else { continue }
            if let levels, !levels.contains(entry.level) { continue }
            counts[entry.message, default: 0] += entry.repeats
        }
        return Set(counts.filter { $0.value > limit }.keys)
    }

    /// Consecutive entries with the same level, source, message and detail become one.
    public static func collapsingRepeats(_ entries: [LogEntry]) -> [LogEntry] {
        var result: [LogEntry] = []
        result.reserveCapacity(entries.count)
        for index in entries.indices {
            if index & 1023 == 0, Task.isCancelled { return [] }
            let entry = entries[index]
            if let last = result.last,
               last.level == entry.level,
               last.source == entry.source,
               last.message == entry.message,
               last.detail == entry.detail {
                result[result.count - 1].repeats += entry.repeats
            } else {
                result.append(entry)
            }
        }
        return result
    }
}

private final class RegexCache: @unchecked Sendable {
    private let lock = NSLock()
    private var cache: [String: NSRegularExpression?] = [:]

    func regex(for pattern: String) -> NSRegularExpression? {
        lock.withLock {
            if let cached = cache[pattern] { return cached }
            let compiled = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
            if cache.count >= 64 { cache.removeAll(keepingCapacity: true) }
            cache[pattern] = compiled
            return compiled
        }
    }
}

/// Fast, precompiled query matcher supporting ASCII byte-scan substring matching,
/// `-term` exclusions, and cached case-insensitive regular expressions.
private struct QueryMatcher {
    private enum Term {
        case ascii([UInt8])
        case unicode(String)

        init(_ text: String) {
            let utf8 = text.utf8
            if utf8.allSatisfy({ $0 < 0x80 }) {
                self = .ascii(utf8.map { $0 >= 65 && $0 <= 90 ? $0 + 32 : $0 })
            } else {
                self = .unicode(text)
            }
        }

        func matches(_ text: String) -> Bool {
            switch self {
            case .ascii(let needle):
                guard !needle.isEmpty else { return true }
                return Self.containsASCII(text, needle: needle)
            case .unicode(let needle):
                return text.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            }
        }

        private static func containsASCII(_ haystack: String, needle: [UInt8]) -> Bool {
            let needleCount = needle.count
            if let matched = haystack.utf8.withContiguousStorageIfAvailable({ buffer -> Bool in
                guard buffer.count >= needleCount else { return false }
                let first = needle[0]
                let limit = buffer.count - needleCount
                var i = 0
                while i <= limit {
                    var b = buffer[i]
                    if b >= 65 && b <= 90 { b &+= 32 }
                    if b == first {
                        var j = 1
                        while j < needleCount {
                            var c = buffer[i &+ j]
                            if c >= 65 && c <= 90 { c &+= 32 }
                            if c != needle[j] { break }
                            j &+= 1
                        }
                        if j == needleCount { return true }
                    }
                    i &+= 1
                }
                return false
            }) {
                return matched
            }
            return haystack.range(of: String(decoding: needle, as: UTF8.self), options: .caseInsensitive) != nil
        }

        func matchesEntry(_ entry: LogEntry) -> Bool {
            matches(entry.message) || matches(entry.source) || (entry.detail.map { matches($0) } ?? false)
        }
    }

    private enum Mode {
        case all
        case regex(NSRegularExpression)
        case terms(positive: [Term], negative: [Term])
    }

    private let mode: Mode

    init(query: String, useRegex: Bool, cache: RegexCache) {
        guard !query.isEmpty else {
            mode = .all
            return
        }
        if useRegex {
            if let regex = cache.regex(for: query) {
                mode = .regex(regex)
            } else {
                // Graceful fallback to literal substring matching when regex is incomplete/invalid.
                mode = .terms(positive: [Term(query)], negative: [])
            }
            return
        }
        let tokens = query.split(whereSeparator: \.isWhitespace)
        var positiveStrings: [String] = []
        var negativeStrings: [String] = []
        for token in tokens {
            if token.hasPrefix("-"), token.count > 1 {
                negativeStrings.append(String(token.dropFirst()))
            } else {
                positiveStrings.append(String(token))
            }
        }
        if negativeStrings.isEmpty {
            // Preserve exact phrase matching when there are no `-term` exclusions.
            mode = .terms(positive: [Term(query)], negative: [])
        } else {
            mode = .terms(positive: positiveStrings.map(Term.init), negative: negativeStrings.map(Term.init))
        }
    }

    func matches(_ entry: LogEntry) -> Bool {
        switch mode {
        case .all:
            return true
        case .regex(let regex):
            return Self.matches(regex, entry.message)
                || Self.matches(regex, entry.source)
                || (entry.detail.map { Self.matches(regex, $0) } ?? false)
        case .terms(let positive, let negative):
            for term in negative where term.matchesEntry(entry) { return false }
            for term in positive where !term.matchesEntry(entry) { return false }
            return true
        }
    }

    private static func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        let range = NSRange(text.startIndex..., in: text)
        return regex.firstMatch(in: text, range: range) != nil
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
