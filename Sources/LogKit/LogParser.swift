import Foundation

/// Turns a log's text into entries. Each app writes one for the log it shows
/// (SMAPI, the Script Extender, an emulator), or uses one of the built-in ones.
public protocol LogParser: Sendable {
    func parse(_ text: String) -> LogDocument
    /// Parses text appended to the end of `document` without reparsing earlier lines.
    /// Defaults to reparsing `tail` in full.
    func parseAppended(_ appended: String, onto document: LogDocument, tail: LogFileTail) -> LogDocument
}

public extension LogParser {
    func parseAppended(_ appended: String, onto document: LogDocument, tail: LogFileTail) -> LogDocument {
        tail.parse(with: self)
    }
}

/// What a line-based parser finds on a line that starts an entry.
public struct ParsedLine: Sendable, Equatable {
    public var time: String?
    public var level: LogLevel
    public var code: String?
    public var source: String
    public var message: String

    public init(time: String? = nil, level: LogLevel, code: String? = nil, source: String = "", message: String) {
        self.time = time
        self.level = level
        self.code = code
        self.source = source
        self.message = message
    }
}

/// The parser most logs need: `parseLine` reads a line that starts an entry
/// and returns nil for one that continues the previous entry (stack traces,
/// multi-line messages). `finish` adds metadata and insights at the end.
public struct LineLogParser: LogParser {
    private let parseLine: @Sendable (Substring) -> ParsedLine?
    private let finish: @Sendable (inout LogDocument) -> Void
    private let extractsLogKitExtras: Bool

    public init(parseLine: @escaping @Sendable (Substring) -> ParsedLine?,
                finish: @escaping @Sendable (inout LogDocument) -> Void = { _ in }) {
        self.parseLine = parseLine
        self.finish = finish
        self.extractsLogKitExtras = false
    }

    init(parseLine: @escaping @Sendable (Substring) -> ParsedLine?,
         extractsLogKitExtras: Bool,
         finish: @escaping @Sendable (inout LogDocument) -> Void = { _ in }) {
        self.parseLine = parseLine
        self.extractsLogKitExtras = extractsLogKitExtras
        self.finish = finish
    }

    public func parse(_ text: String) -> LogDocument {
        var entries: [LogEntry] = []
        entries.reserveCapacity(text.utf8.count / 80)
        LogLines.forEach(in: text) { line in
            if let parsed = parseLine(line) {
                entries.append(LogEntry(id: entries.count, time: parsed.time, level: parsed.level, code: parsed.code,
                                        source: parsed.source, message: parsed.message))
            } else if !line.isEmpty {
                if entries.isEmpty {
                    // Text before the first entry (a banner): kept as a plain message.
                    entries.append(LogEntry(id: 0, level: .info, source: "", message: String(line)))
                } else {
                    entries[entries.count - 1].message += "\n" + String(line)
                }
            }
        }
        var document = LogDocument(entries: entries)
        if extractsLogKitExtras { LogKitFormat.readExtras(&document, from: 0) }
        finish(&document)
        return document
    }

    public func parseAppended(_ appended: String, onto previous: LogDocument, tail: LogFileTail) -> LogDocument {
        var entries = previous.entries
        let firstNewIndex = entries.count
        var trailingContinuation: [Substring] = []
        var sawNewEntry = false
        LogLines.forEach(in: appended) { line in
            if let parsed = parseLine(line) {
                sawNewEntry = true
                entries.append(LogEntry(id: entries.count, time: parsed.time, level: parsed.level, code: parsed.code,
                                        source: parsed.source, message: parsed.message))
            } else if !line.isEmpty {
                if entries.isEmpty {
                    sawNewEntry = true
                    entries.append(LogEntry(id: 0, level: .info, source: "", message: String(line)))
                } else if !sawNewEntry {
                    trailingContinuation.append(line)
                } else {
                    entries[entries.count - 1].message += "\n" + String(line)
                }
            }
        }
        if !trailingContinuation.isEmpty {
            if extractsLogKitExtras {
                LogKitFormat.applyExtras(lines: trailingContinuation, to: &entries[firstNewIndex - 1])
            } else {
                entries[firstNewIndex - 1].message += "\n" + trailingContinuation.joined(separator: "\n")
            }
        }
        var document = LogDocument(entries: entries, truncated: tail.truncated)
        if extractsLogKitExtras { LogKitFormat.readExtras(&document, from: firstNewIndex) }
        finish(&document)
        return document
    }
}

/// Splits text into lines without a Regex per line (seconds on a 50,000-line
/// log) and with CRLF endings (Swift treats "\r\n" as one Character, so
/// splitting on "\n" misses them).
public enum LogLines {
    public static func forEach(in text: String, _ body: (Substring) -> Void) {
        let utf8 = text.utf8
        var start = utf8.startIndex
        var index = start
        func emit(upTo end: String.Index) {
            var end = end
            if end > start, utf8[utf8.index(before: end)] == 0x0D { end = utf8.index(before: end) }
            body(text[start..<end])
        }
        while index != utf8.endIndex {
            if utf8[index] == 0x0A {
                emit(upTo: index)
                start = utf8.index(after: index)
            }
            index = utf8.index(after: index)
        }
        if start != utf8.endIndex { emit(upTo: utf8.endIndex) }
    }
}

/// "[14:05:09 WARN Source] message", the format SMAPI and many game tools
/// use. The level word can be padded ("[14:05:09 INFO  game]").
public struct BracketLogParser: LogParser {
    private let finish: @Sendable (inout LogDocument) -> Void

    public init(finish: @escaping @Sendable (inout LogDocument) -> Void = { _ in }) {
        self.finish = finish
    }

    public func parse(_ text: String) -> LogDocument {
        LineLogParser(parseLine: Self.parseLine, finish: finish).parse(text)
    }

    public func parseAppended(_ appended: String, onto document: LogDocument, tail: LogFileTail) -> LogDocument {
        LineLogParser(parseLine: Self.parseLine, finish: finish).parseAppended(appended, onto: document, tail: tail)
    }

    public static func parseLine(_ line: Substring) -> ParsedLine? {
        guard line.first == "[", let close = line.firstIndex(of: "]") else { return nil }
        let inside = line[line.index(after: line.startIndex)..<close]
        let parts = inside.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count == 3 else { return nil }
        let time = parts[0]
        guard time.first?.isNumber == true, time.contains(":"),
              time.allSatisfy({ $0.isNumber || $0 == ":" || $0 == "." }),
              let level = LogLevel(code: parts[1])
        else { return nil }
        var message = line[line.index(after: close)...]
        if message.first == " " { message = message.dropFirst() }
        return ParsedLine(time: String(time), level: level, code: String(parts[1]),
                          source: parts[2].trimmingCharacters(in: .whitespaces), message: String(message))
    }
}

/// The format `LogStore` writes: "2026-11-06T22:14:05-05:00 WARN [Source] message".
/// Times are local with their offset, so the viewer shows "22:14:05" as is.
/// Under a message, lines starting with "  │ " are its details, and "  (×12)"
/// says how many times it was logged in a row.
public enum LogKitFormat {
    public static let parser = LineLogParser(parseLine: parseLine, extractsLogKitExtras: true)

    /// LogKit's format with the app's own finish step (metadata, insights);
    /// details and repeat counts are read first.
    public static func parser(finish: @escaping @Sendable (inout LogDocument) -> Void) -> LineLogParser {
        LineLogParser(parseLine: parseLine, extractsLogKitExtras: true, finish: finish)
    }

    static let detailPrefix = "  │ "
    static let repeatsPrefix = "  (×"
    static let escapePrefix = "  \\ "

    private static let calendarCache = GregorianCalendarCache()

    /// Moves detail lines and repeat counts out of the messages into
    /// `LogEntry.detail` and `LogEntry.repeats`.
    public static func readExtras(_ document: inout LogDocument) {
        readExtras(&document, from: 0)
    }

    static func readExtras(_ document: inout LogDocument, from startIndex: Int) {
        guard startIndex < document.entries.count else { return }
        for index in startIndex..<document.entries.count where document.entries[index].message.utf8.contains(0x0A) {
            var message: [Substring] = [], detail: [Substring] = []
            var repeats: Int?
            var unescaped = false
            let lines = document.entries[index].message.split(separator: "\n", omittingEmptySubsequences: false)
            for (offset, line) in lines.enumerated() {
                if offset == 0 {
                    message.append(line)
                } else if line.hasPrefix(escapePrefix) {
                    message.append(line.dropFirst(escapePrefix.count))
                    unescaped = true
                } else if line.hasPrefix(detailPrefix) {
                    detail.append(line.dropFirst(detailPrefix.count))
                } else if line.hasPrefix(repeatsPrefix), line.hasSuffix(")"),
                          let count = Int(line.dropFirst(repeatsPrefix.count).dropLast()) {
                    repeats = count
                } else {
                    message.append(line)
                }
            }
            guard !detail.isEmpty || repeats != nil || unescaped else { continue }
            document.entries[index].message = message.joined(separator: "\n")
            if !detail.isEmpty { document.entries[index].detail = detail.joined(separator: "\n") }
            if let repeats { document.entries[index].repeats = repeats }
        }
    }

    /// Applies newly appended continuation lines (e.g. a deferred `  (×N)` or `  │ ` detail)
    /// to an already-parsed entry without re-scanning earlier unescaped lines.
    static func applyExtras(lines: [Substring], to entry: inout LogEntry) {
        var messageExtra: [Substring] = []
        var detailExtra: [Substring] = []
        var repeats: Int?
        for line in lines {
            if line.hasPrefix(escapePrefix) {
                messageExtra.append(line.dropFirst(escapePrefix.count))
            } else if line.hasPrefix(detailPrefix) {
                detailExtra.append(line.dropFirst(detailPrefix.count))
            } else if line.hasPrefix(repeatsPrefix), line.hasSuffix(")"),
                      let count = Int(line.dropFirst(repeatsPrefix.count).dropLast()) {
                repeats = count
            } else {
                messageExtra.append(line)
            }
        }
        if !messageExtra.isEmpty {
            entry.message += "\n" + messageExtra.joined(separator: "\n")
        }
        if !detailExtra.isEmpty {
            let joined = detailExtra.joined(separator: "\n")
            entry.detail = entry.detail.map { $0 + "\n" + joined } ?? joined
        }
        if let repeats {
            entry.repeats = repeats
        }
    }

    /// The line under a message logged `count` times in a row.
    public static func repeatsLine(_ count: Int) -> String { "  (×\(count))" }

    public static func parseLine(_ line: Substring) -> ParsedLine? {
        let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count >= 19, parts[0].dropFirst(10).first == "T",
              let level = LogLevel(code: parts[1])
        else { return nil }
        let time = String(parts[0].dropFirst(11).prefix(8))
        var rest = parts[2]
        var source = ""
        if rest.first == "[", let close = rest.firstIndex(of: "]") {
            source = String(rest[rest.index(after: rest.startIndex)..<close])
            rest = rest[rest.index(after: close)...]
            if rest.first == " " { rest = rest.dropFirst() }
        }
        return ParsedLine(time: time, level: level, code: String(parts[1]), source: source, message: String(rest))
    }

    /// One line (or more, for a multi-line message or details) in this format.
    public static func line(date: Date, level: LogLevel, source: String, message: String, detail: String? = nil,
                            timeZone: TimeZone = .current) -> String {
        // "[] " marks a missing source when the message itself starts with "[",
        // so "[Steam] connected" doesn't read back as from Steam.
        let sourcePrefix = !source.isEmpty ? "[\(source)] " : message.hasPrefix("[") ? "[] " : ""
        let formattedMessage: String
        if message.utf8.contains(0x0A) {
            let parts = message.split(separator: "\n", omittingEmptySubsequences: false)
            var lines: [String] = []
            lines.reserveCapacity(parts.count)
            for (offset, part) in parts.enumerated() {
                if offset > 0 && (part.hasPrefix(detailPrefix) || part.hasPrefix(repeatsPrefix) || part.hasPrefix(escapePrefix)) {
                    lines.append(escapePrefix + part)
                } else {
                    lines.append(String(part))
                }
            }
            formattedMessage = lines.joined(separator: "\n")
        } else {
            formattedMessage = message
        }
        var line = "\(timestamp(date, timeZone: timeZone)) \(level.code) \(sourcePrefix)\(formattedMessage)"
        if let detail, !detail.isEmpty {
            for part in detail.split(separator: "\n", omittingEmptySubsequences: false) {
                line += "\n" + detailPrefix + part
            }
        }
        return line
    }

    /// "2026-11-06T22:14:05-05:00", built by hand: DateFormatter isn't Sendable.
    public static func timestamp(_ date: Date, timeZone: TimeZone = .current) -> String {
        let calendar = calendarCache.calendar(for: timeZone)
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let offset = timeZone.secondsFromGMT(for: date)
        let sign = offset < 0 ? "-" : "+"
        let hours = abs(offset) / 3600, minutes = abs(offset) % 3600 / 60
        return String(format: "%04d-%02d-%02dT%02d:%02d:%02d%@%02d:%02d",
                      c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0, c.second ?? 0,
                      sign, hours, minutes)
    }
}

private final class GregorianCalendarCache: @unchecked Sendable {
    private let lock = NSLock()
    private var calendars: [TimeZone: Calendar] = [:]

    func calendar(for timeZone: TimeZone) -> Calendar {
        lock.withLock {
            if let cached = calendars[timeZone] { return cached }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            if calendars.count >= 16 { calendars.removeAll(keepingCapacity: true) }
            calendars[timeZone] = calendar
            return calendar
        }
    }
}
