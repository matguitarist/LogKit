import Foundation
import Testing
@testable import LogKit

@Suite("Parsers")
struct ParserTests {
    @Test("Bracket lines: time, padded level, source, message; continuation lines join the entry")
    func bracketLines() {
        let text = """
        [14:05:09 INFO  SMAPI] SMAPI 4.1.10 with Stardew Valley 1.6.15 on macOS
        [14:05:10 WARN  Content Patcher] Missing token
        at Something.Run()
        [14:05:11 ERROR game] Crash
        """
        let entries = BracketLogParser().parse(text).entries
        #expect(entries.count == 3)
        #expect(entries[0] == LogEntry(id: 0, time: "14:05:09", level: .info, code: "INFO", source: "SMAPI",
                                       message: "SMAPI 4.1.10 with Stardew Valley 1.6.15 on macOS"))
        #expect(entries[1].source == "Content Patcher")
        #expect(entries[1].level == .warning)
        #expect(entries[1].message == "Missing token\nat Something.Run()")
        #expect(entries[2].level == .error)
    }

    @Test("CRLF endings are split like LF")
    func crlf() {
        let entries = BracketLogParser().parse("[01:02:03 INFO A] one\r\n[01:02:04 DEBUG B] two\r\n").entries
        #expect(entries.map(\.message) == ["one", "two"])
    }

    @Test("Text before the first entry is kept as a plain message")
    func banner() {
        let entries = BracketLogParser().parse("Log started\n[01:02:03 INFO A] one").entries
        #expect(entries.map(\.message) == ["Log started", "one"])
        #expect(entries[0].source == "")
    }

    @Test("Lines that only look like entries continue the previous one")
    func notEntries() {
        #expect(BracketLogParser.parseLine("[not a time INFO A] x") == nil)
        #expect(BracketLogParser.parseLine("[01:02:03 NOPE A] x") == nil)
        #expect(BracketLogParser.parseLine("plain text") == nil)
    }

    @Test("Common level words map onto the six levels")
    func levelWords() {
        #expect(LogLevel(code: "warning") == .warning)
        #expect(LogLevel(code: "ERR") == .error)
        #expect(LogLevel(code: "Fatal") == .critical)
        #expect(LogLevel(code: "NOTICE") == .info)
        #expect(LogLevel(code: "chatty") == nil)
    }

    @Test("LogKit's own format reads back what it writes")
    func ownFormatRoundTrip() throws {
        let zone = try #require(TimeZone(secondsFromGMT: -5 * 3600))
        let date = Date(timeIntervalSince1970: 1_793_934_845)   // 2026-11-06T03:14:05Z
        let line = LogKitFormat.line(date: date, level: .warning, source: "Install", message: "Patch failed", timeZone: zone)
        #expect(line == "2026-11-05T22:14:05-05:00 WARN [Install] Patch failed")
        let parsed = try #require(LogKitFormat.parseLine(Substring(line)))
        #expect(parsed == ParsedLine(time: "22:14:05", level: .warning, code: "WARN", source: "Install", message: "Patch failed"))
    }

    @Test("LogKit's format without a source")
    func ownFormatNoSource() throws {
        let parsed = try #require(LogKitFormat.parseLine("2026-11-05T22:14:05+01:00 INFO started"))
        #expect(parsed.source == "")
        #expect(parsed.message == "started")
    }

    @Test("A message that starts with brackets, logged without a source, reads back without one")
    func ownFormatBracketMessage() throws {
        let line = LogKitFormat.line(date: Date(timeIntervalSince1970: 0), level: .info, source: "", message: "[Steam] connected")
        let parsed = try #require(LogKitFormat.parseLine(Substring(line)))
        #expect(parsed.source == "")
        #expect(parsed.message == "[Steam] connected")
        // Lines written before stay as they were read.
        #expect(LogKitFormat.parseLine("2026-11-05T22:14:05+01:00 INFO [App] started")?.source == "App")
    }

    @Test("A custom line parser and its finish step")
    func customParser() {
        let parser = LineLogParser(parseLine: { line in
            guard line.hasPrefix("E ") || line.hasPrefix("I ") else { return nil }
            return ParsedLine(level: line.hasPrefix("E") ? .error : .info, code: String(line.prefix(1)),
                              source: "VM", message: String(line.dropFirst(2)))
        }, finish: { document in
            document.metadata = [LogMetadata("\(document.entries.count) lines", symbol: "number")]
        })
        let document = parser.parse("I boot\nE oops\n")
        #expect(document.entries.map(\.displayCode) == ["I", "E"])
        #expect(document.metadata.first?.label == "2 lines")
    }

    @Test("Multiline messages with continuation lines resembling details or repeat counts round-trip intact")
    func multilineEscapingRoundTrip() {
        let message = "Tree output:\n  │ branch one\n  (×4)\n  \\ already escaped\nnormal line"
        let line = LogKitFormat.line(
            date: Date(timeIntervalSince1970: 1_793_934_845),
            level: .warning,
            source: "CLI",
            message: message,
            detail: "actual detail\nsecond detail"
        ) + "\n" + LogKitFormat.repeatsLine(3) + "\n"
        let parsed = LogKitFormat.parser.parse(line)
        #expect(parsed.entries.count == 1)
        #expect(parsed.entries[0].message == message)
        #expect(parsed.entries[0].detail == "actual detail\nsecond detail")
        #expect(parsed.entries[0].repeats == 3)
    }

    @Test("Incremental parseAppended matches full parse for new lines, continuations, details, repeats and finish")
    func incrementalParseAppended() throws {
        let url = URL(filePath: "/tmp/inc.log")
        let parser = LogKitFormat.parser { doc in
            doc.metadata = [LogMetadata("\(doc.entries.count) entries", symbol: "number")]
        }
        let date = Date(timeIntervalSince1970: 1_793_934_845)
        let part1 = LogKitFormat.line(date: date, level: .info, source: "App",
                                      message: "hello\n  │ literal", detail: "d1") + "\n"
        let part2 = "  │ d2\n" + LogKitFormat.repeatsLine(4) + "\n"
            + LogKitFormat.line(date: date, level: .error, source: "App", message: "boom") + "\n"
        let fullText = part1 + part2
        let tail = LogFileTail(url: url, maxBytes: 10_000, data: Data(fullText.utf8), startOffset: 0)
        let initial = parser.parse(part1)
        let incremental = parser.parseAppended(part2, onto: initial, tail: tail)
        let full = parser.parse(fullText)
        #expect(incremental.entries == full.entries)
        #expect(incremental.metadata == full.metadata)
        #expect(incremental.entries[0].message == "hello\n  │ literal")
        #expect(incremental.entries[0].detail == "d1\nd2")
        #expect(incremental.entries[0].repeats == 4)
    }
}
