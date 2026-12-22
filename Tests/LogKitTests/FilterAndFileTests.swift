import Foundation
import Testing
@testable import LogKit
import LogKitUI

private func entry(_ id: Int, _ level: LogLevel, _ source: String, _ message: String) -> LogEntry {
    LogEntry(id: id, time: "00:00:0\(id % 10)", level: level, source: source, message: message)
}

private let sample: [LogEntry] = [
    entry(0, .info, "App", "started"),
    entry(1, .warning, "Dolphin", "slow shader"),
    entry(2, .warning, "Dolphin", "slow shader"),
    entry(3, .error, "RetroArch", "core missing"),
    entry(4, .debug, "App", "tick"),
    entry(5, .trace, "App", "detail"),
]

@Suite("Filter, summary, Clear")
struct FilterTests {
    @Test("Trace is hidden by default; levels, source and search combine")
    func filter() {
        #expect(LogFilter().apply(to: sample).map(\.id) == [0, 1, 2, 3, 4])
        #expect(LogFilter(levels: [.warning, .error]).apply(to: sample).map(\.id) == [1, 2, 3])
        #expect(LogFilter(source: "App").apply(to: sample).map(\.id) == [0, 4])
        #expect(LogFilter(query: "SHADER").apply(to: sample).map(\.id) == [1, 2])
        #expect(LogFilter(query: "retro").apply(to: sample).map(\.id) == [3])
    }

    @Test("Repeats fold into one line with a count, preserving distinct details")
    func repeats() {
        let shown = LogFilter(collapseRepeats: true).apply(to: sample)
        #expect(shown.map(\.id) == [0, 1, 3, 4])
        #expect(shown[1].repeats == 2)

        let withDetails = [
            LogEntry(id: 0, level: .error, source: "Net", message: "request failed", detail: "HTTP 500"),
            LogEntry(id: 1, level: .error, source: "Net", message: "request failed", detail: "HTTP 502"),
            LogEntry(id: 2, level: .error, source: "Net", message: "request failed", detail: "HTTP 502"),
        ]
        let collapsed = LogFilter.collapsingRepeats(withDetails)
        #expect(collapsed.count == 2)
        #expect(collapsed[0].detail == "HTTP 500" && collapsed[0].repeats == 1)
        #expect(collapsed[1].detail == "HTTP 502" && collapsed[1].repeats == 2)
    }

    @Test("Search trims whitespace and newlines, supports negative -term exclusion and regex with graceful fallback")
    func searchModes() {
        // Trims newlines/tabs
        #expect(LogFilter(query: " \n\tshader\r\n ").apply(to: sample).map(\.id) == [1, 2])
        #expect(!LogFilter(query: " \n\t ").narrows(LogFilter()))

        // Negative search (-term)
        #expect(LogFilter(query: "-dolphin").apply(to: sample).map(\.id) == [0, 3, 4])
        #expect(LogFilter(query: "App -tick").apply(to: sample).map(\.id) == [0])
        #expect(LogFilter(query: "-dolphin -app").apply(to: sample).map(\.id) == [3])
        // Standalone "-" is treated literally, not as an empty exclusion
        let dashLog = [entry(0, .info, "A", "foo - bar"), entry(1, .info, "A", "plain")]
        #expect(LogFilter(query: "-").apply(to: dashLog).map(\.id) == [0])

        // Regex search (case-insensitive)
        var regexFilter = LogFilter(query: "slow\\s+sh[a-z]+", useRegex: true)
        #expect(regexFilter.isQueryValid)
        #expect(regexFilter.apply(to: sample).map(\.id) == [1, 2])

        // Invalid regex falls back gracefully to literal case-insensitive matching
        let bracketLog = [entry(0, .info, "A", "found [unclosed token"), entry(1, .info, "A", "other")]
        regexFilter.query = "[UNCLOSED"
        #expect(!regexFilter.isQueryValid)
        #expect(regexFilter.apply(to: bracketLog).map(\.id) == [0])
    }

    @Test("noisyMessages only counts entries matching the active level filter")
    func noisyRespectsLevels() {
        var log: [LogEntry] = [entry(0, .info, "App", "heartbeat")]
        for i in 1...10 {
            log.append(entry(i, .trace, "App", "heartbeat"))
        }
        // Trace is disabled by default; 10 hidden trace entries must not hide the 1 info entry.
        let filter = LogFilter(levels: [.info, .warning, .error, .critical], collapseRepeats: true, repeatLimit: 3)
        #expect(filter.apply(to: log).map(\.id) == [0])
        // With trace enabled, total is 11 > 3, so both are considered noisy.
        let withTrace = LogFilter(levels: Set(LogLevel.allCases), collapseRepeats: true, repeatLimit: 3)
        #expect(withTrace.apply(to: log).isEmpty)
    }

    @Test("Filtering stops early when its Task is cancelled")
    func filterRespectsCancellation() async {
        let large = (0..<4000).map { entry($0, .info, "App", "line \($0)") }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return LogFilter(query: "line").apply(to: large)
        }
        #expect(await task.value.isEmpty)
    }

    @Test("With a repeat limit, Hide Repeats also hides a message below Warning logged too often, even between others")
    func repeatLimit() {
        var log: [LogEntry] = []
        for i in 0..<4 {
            log.append(entry(i * 3, .debug, "Lua", "polling"))
            log.append(entry(i * 3 + 1, .warning, "Lua", "polling"))
            log.append(entry(i * 3 + 2, .info, "App", "frame \(i)"))
        }
        // Debug "polling" 4 times; the Warning with the same text 4 times too.
        let levels = Set(LogLevel.allCases)
        var filter = LogFilter(levels: levels, collapseRepeats: true, repeatLimit: 3)
        let shown = filter.apply(to: log)
        #expect(!shown.contains { $0.level == .debug })               // hidden: logged 4 > 3 times
        #expect(shown.filter { $0.level == .warning }.count == 4)     // a warning always shows
        filter.repeatLimit = 4
        #expect(filter.apply(to: log).filter { $0.level == .debug }.count == 4)   // not more than 4
        filter.repeatLimit = 3
        filter.collapseRepeats = false
        #expect(filter.apply(to: log).count == log.count)             // only with Hide Repeats on
        // Show All Messages keeps the app's limit.
        #expect(LogFilter(source: "Lua").reset(to: LogFilter(repeatLimit: 50)).repeatLimit == 50)
    }

    @Test("Problems: worst first, then most frequent; counts include repeats")
    func summary() {
        let summary = LogSummary(entries: sample)
        #expect(summary.counts[.warning] == 2)
        #expect(summary.problems.map(\.source) == ["RetroArch", "Dolphin"])
        #expect(summary.problems[1].count == 2)
        #expect(summary.problemsHaveSources)
        #expect(!LogSummary(entries: [LogEntry(id: 0, level: .error, source: "", message: "x")]).problemsHaveSources)
        #expect(summary.sources.first == "App")
    }

    @Test("A problem without a source is named \"—\" but filters on the empty source, so its chip shows its messages")
    func sourcelessProblem() throws {
        let entries = [LogEntry(id: 0, level: .error, source: "", message: "x"), entry(1, .warning, "Dolphin", "slow")]
        let problem = try #require(LogSummary(entries: entries).problems.first { $0.title == "—" })
        #expect(problem.source == "")
        #expect(LogFilter(source: problem.source).apply(to: entries).map(\.id) == [0])
        #expect(LogSummary(entries: entries).problemsHaveSources)
        #expect(!LogSummary(entries: [entries[0]]).problemsHaveSources)
    }

    @Test("A filter narrows by level, source or search, not by folding repeats; reset goes back to the start")
    func narrowAndReset() {
        let start = LogFilter(levels: [.info, .warning, .error, .critical])
        var filter = start
        #expect(!filter.narrows(start))
        filter.collapseRepeats = true
        #expect(!filter.narrows(start))
        filter.levels.insert(.debug)
        #expect(!filter.narrows(start))   // shows more, hides nothing
        filter.levels.remove(.info)
        #expect(filter.narrows(start))
        filter = start
        filter.source = "Lua"
        #expect(filter.narrows(start))
        filter.source = nil
        filter.query = "  "
        #expect(!filter.narrows(start))
        filter.query = "Mods/MCM"
        filter.levels = [.error]
        filter.collapseRepeats = true
        let reset = filter.reset(to: start)
        #expect(reset.levels == start.levels && reset.source == nil && reset.query.isEmpty)
        #expect(reset.collapseRepeats)    // the person's choice stays
    }

    @Test("The source menu lists every source, most messages first, without a header's blank source")
    func sourceList() {
        let header = LogEntry(id: 100, level: .trace, source: "", message: "=== BG3SE-macOS v0.44.0 ===")
        let summary = LogSummary(entries: [header] + sample)
        #expect(summary.sources.first == "App")
        #expect(!summary.sources.contains(""))
        #expect(Set(summary.sources) == Set(sample.map(\.source)))
    }

    @Test("Clear hides what came before, only for the same file and session")
    func clearMark() throws {
        let url = URL(filePath: "/tmp/a.log")
        let document = LogDocument(entries: sample)
        let mark = ClearMark(file: url, session: document.sessionKey, entryCount: 4)
        #expect(try #require(mark.apply(to: document, file: url)).entries.map(\.id) == [4, 5])
        #expect(mark.apply(to: document, file: URL(filePath: "/tmp/b.log")) == nil)
        let newSession = LogDocument(entries: [entry(0, .info, "App", "started again")] + sample)
        #expect(mark.apply(to: newSession, file: url) == nil)
    }

    @Test("A file's Clear remembers a byte offset: right after more lines, gone for a new session")
    func clearByOffset() throws {
        let url = URL(filePath: "/tmp/a.log")
        let parser = BracketLogParser()
        let before = Data("[00:00:01 INFO A] one\n[00:00:02 INFO A] two\n".utf8)
        let tail = LogFileTail(url: url, maxBytes: 1000, data: before, startOffset: 0)
        let mark = ClearMark(file: url, tail: tail)
        #expect(mark.byteOffset == UInt64(before.count))
        let grown = LogFileTail(url: url, maxBytes: 1000, data: before + Data("[00:00:03 INFO A] three\n".utf8), startOffset: 0)
        let cleared = try #require(mark.apply(to: grown.parse(with: parser), tail: grown, file: url, parser: parser))
        #expect(cleared.entries.map(\.message) == ["three"])
        #expect(cleared.entries.map(\.id) == [2])
        // Read from later on: all of it came after the Clear.
        let later = LogFileTail(url: url, maxBytes: 10, data: Data("[00:00:09 INFO A] nine\n".utf8), startOffset: 500)
        #expect(mark.apply(to: later.parse(with: parser), tail: later, file: url, parser: parser)?.entries.count == 1)
        // Shorter than the mark, or other bytes before it: a new session.
        let short = LogFileTail(url: url, maxBytes: 1000, data: Data("[00:00:01 INFO A] x\n".utf8), startOffset: 0)
        #expect(mark.apply(to: short.parse(with: parser), tail: short, file: url, parser: parser) == nil)
        let other = LogFileTail(url: url, maxBytes: 1000, data: Data(repeating: 0x41, count: before.count) + Data("\n".utf8), startOffset: 0)
        #expect(mark.apply(to: other.parse(with: parser), tail: other, file: url, parser: parser) == nil)
        #expect(mark.apply(to: grown.parse(with: parser), tail: grown, file: URL(filePath: "/tmp/b.log"), parser: parser) == nil)
    }

    @Test("Clear for a store hides by id")
    func clearByID() throws {
        let mark = ClearMark(lastID: 2)
        #expect(try #require(mark.apply(to: LogDocument(entries: sample), file: nil)).entries.map(\.id) == [3, 4, 5])
    }

    @Test("Clear remembers when it happened, so the viewer can say \"Cleared at …\"")
    func clearDate() throws {
        let before = Date.now
        let mark = ClearMark(lastID: 2)
        #expect(mark.date >= before && mark.date <= .now)
        let earlier = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(ClearMark(lastID: 2, date: earlier).date == earlier)
    }

    @Test("Text for a bug report")
    func text() {
        var repeated = sample[1]
        repeated.repeats = 3
        #expect(LogDocument.text(of: [repeated]) == "00:00:01 WARN [Dolphin] slow shader (×3)")
    }
}

@Suite("Files")
struct FileTests {
    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "LogKitTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @Test("A big file is read from its end, without the cut first line")
    func tail() throws {
        let url = try temporaryFolder().appending(path: "big.log")
        let lines = (0..<1000).map { "[00:00:00 INFO A] line \($0)" }
        try lines.joined(separator: "\r\n").write(to: url, atomically: true, encoding: .utf8)
        let (text, truncated) = try LogFiles.readTail(of: url, maxBytes: 300)
        #expect(truncated)
        let entries = BracketLogParser().parse(text).entries
        #expect(entries.allSatisfy { $0.source == "A" })
        #expect(entries.last?.message == "line 999")

        let whole = try LogFiles.load(url, parser: BracketLogParser())
        #expect(!whole.truncated)
        #expect(whole.entries.count == 1000)
    }

    @Test("Export replaces the destination only once the copy worked, and says why it failed")
    func export() throws {
        let folder = try temporaryFolder()
        let log = folder.appending(path: "App.log"), destination = folder.appending(path: "Export.log")
        try "new".write(to: log, atomically: true, encoding: .utf8)
        try "old".write(to: destination, atomically: true, encoding: .utf8)
        try LogFiles.export(log, to: destination)
        #expect(try String(contentsOf: destination, encoding: .utf8) == "new")
        #expect(throws: (any Error).self) { try LogFiles.export(folder.appending(path: "missing.log"), to: destination) }
        #expect(try String(contentsOf: destination, encoding: .utf8) == "new")
        let fresh = folder.appending(path: "Fresh.log")
        try LogFiles.export(log, to: fresh)
        #expect(try String(contentsOf: fresh, encoding: .utf8) == "new")
    }

    @Test("Following a file reads only what was added, and reads it all again when it was replaced")
    func followTail() throws {
        let url = try temporaryFolder().appending(path: "live.log")
        func append(_ text: String) throws {
            let handle = try FileHandle(forWritingTo: url)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(text.utf8))
            try handle.close()
        }
        try (0..<20).map { "[00:00:00 INFO A] line \($0)\n" }.joined().write(to: url, atomically: false, encoding: .utf8)
        var tail = try LogFiles.tail(of: url, maxBytes: 200)
        let firstStart = tail.startOffset
        try append("[00:00:01 INFO A] more 1\n[00:00:01 INFO A] more 2\n")
        tail = try tail.updated()
        // The same as reading the end again from scratch.
        let fresh = try LogFiles.tail(of: url, maxBytes: 200)
        #expect(tail.endOffset == fresh.endOffset)
        #expect(tail.startOffset > firstStart)
        #expect(tail.text.hasSuffix("more 2\n"))
        #expect(tail.text.hasPrefix("[00:00:"))
        #expect(tail.data.count <= 200)
        #expect(try tail.updated().endOffset == tail.endOffset)   // nothing new

        // Unbounded: everything stays.
        var whole = try LogFiles.tail(of: url)
        try append("[00:00:02 INFO A] last\n")
        whole = try whole.updated()
        #expect(whole.parse(with: BracketLogParser()).entries.count == 23)

        // Written over: read again from the start.
        try "[00:00:03 INFO A] fresh\n".write(to: url, atomically: false, encoding: .utf8)
        whole = try whole.updated()
        #expect(whole.startOffset == 0)
        #expect(whole.parse(with: BracketLogParser()).entries.map(\.message) == ["fresh"])
    }

    @Test("Copy Log File reads text that isn't UTF-8, and only the end of a big file")
    func copyText() throws {
        let url = try temporaryFolder().appending(path: "latin1.log")
        try Data([0x63, 0x61, 0x66, 0xE9, 0x0A]).write(to: url)   // "café" in Latin-1
        #expect((try? String(contentsOf: url, encoding: .utf8)) == nil)   // what Copy Log File used, and failed on
        let (text, truncated) = try LogFiles.readTail(of: url, maxBytes: 100)
        #expect(text.hasPrefix("caf"))
        #expect(!truncated)
        let big = url.deletingLastPathComponent().appending(path: "big.log")
        try (0..<100).map { "line \($0)\n" }.joined().write(to: big, atomically: true, encoding: .utf8)
        let end = try LogFiles.readTail(of: big, maxBytes: 50)
        #expect(end.truncated && end.text.hasSuffix("line 99\n") && end.text.utf8.count <= 50)
    }

    @Test("Sessions: newest first, filtered by prefix and extension")
    func sessions() throws {
        let folder = try temporaryFolder()
        let manager = FileManager.default
        for (index, name) in ["bg3se_1.log", "bg3se_2.log", "other.log", "notes.md"].enumerated() {
            let url = folder.appending(path: name)
            try "x".write(to: url, atomically: true, encoding: .utf8)
            try manager.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(1000 + index))], ofItemAtPath: url.path(percentEncoded: false))
        }
        #expect(LogFiles.sessions(in: folder, prefix: "bg3se_").map(\.lastPathComponent) == ["bg3se_2.log", "bg3se_1.log"])
        #expect(LogFiles.sessions(in: folder).count == 3)
    }

    @Test("A link to the newest session (latest.log) changes date when the session writes, so follow live sees it")
    func linkDate() throws {
        let folder = try temporaryFolder()
        let manager = FileManager.default
        let session = folder.appending(path: "bg3se_1.log"), link = folder.appending(path: "latest.log")
        try "x".write(to: session, atomically: true, encoding: .utf8)
        try manager.createSymbolicLink(at: link, withDestinationURL: session)
        let written = Date(timeIntervalSince1970: 2_000_000_000)
        try manager.setAttributes([.modificationDate: written], ofItemAtPath: session.path(percentEncoded: false))
        #expect(LogFiles.modificationDate(of: link) == written)
        #expect(LogFiles.modificationDate(of: folder.appending(path: "missing.log")) == nil)
    }

    @Test("Negative maxBytes does not crash and clamps cleanly to zero")
    func negativeMaxBytes() throws {
        let url = try temporaryFolder().appending(path: "neg.log")
        try "[00:00:01 INFO A] hello\n".write(to: url, atomically: true, encoding: .utf8)
        let tail = try LogFiles.tail(of: url, maxBytes: -500)
        #expect(tail.maxBytes == 0)
        #expect(tail.data.isEmpty)
        let updated = try tail.updated()
        #expect(updated.data.isEmpty)
    }

    @Test("LogFileTail.updated skips huge growth directly to the end and preserves no-newline slices")
    func tailLargeJumpAndNoNewline() throws {
        let url = try temporaryFolder().appending(path: "jump.log")
        func append(_ text: String) throws {
            let handle = try FileHandle(forWritingTo: url)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(text.utf8))
            try handle.close()
        }

        // Large jump (> maxBytes)
        try "[00:00:00 INFO A] start\n".write(to: url, atomically: false, encoding: .utf8)
        var tail = try LogFiles.tail(of: url, maxBytes: 120)
        let burst = (0..<200).map { "[00:00:01 INFO A] burst line \($0)\n" }.joined()
        try append(burst)
        tail = try tail.updated()
        let fresh = try LogFiles.tail(of: url, maxBytes: 120)
        #expect(tail.data == fresh.data)
        #expect(tail.startOffset == fresh.startOffset)
        #expect(tail.text.hasSuffix("burst line 199\n"))

        // No-newline growth past maxBytes keeps the trailing slice instead of wiping all data
        let noNewlineURL = try temporaryFolder().appending(path: "nonl.log")
        try String(repeating: "a", count: 40).write(to: noNewlineURL, atomically: false, encoding: .utf8)
        var noNL = try LogFiles.tail(of: noNewlineURL, maxBytes: 50)
        let handle = try FileHandle(forWritingTo: noNewlineURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(String(repeating: "b", count: 30).utf8))
        try handle.close()
        noNL = try noNL.updated()
        #expect(noNL.data.count == 50)
        #expect(noNL.text == String(repeating: "a", count: 20) + String(repeating: "b", count: 30))
    }

    @Test("LogFileTail.update reports clean incremental appends and unchanged polls")
    func incrementalTailUpdate() throws {
        let url = try temporaryFolder().appending(path: "inc.log")
        let parser = BracketLogParser()
        try "[00:00:01 INFO A] one\n".write(to: url, atomically: false, encoding: .utf8)
        let tail1 = try LogFiles.tail(of: url, maxBytes: 4096)
        let doc1 = tail1.parse(with: parser)

        let noChange = try tail1.update()
        #expect(noChange.unchanged)
        #expect(noChange.appended == nil)
        #expect(noChange.parse(with: parser, previous: doc1).entries == doc1.entries)

        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("[00:00:02 WARN B] two\n".utf8))
        try handle.close()

        let grew = try tail1.update()
        #expect(!grew.unchanged)
        #expect(grew.appended != nil)
        let doc2 = grew.parse(with: parser, previous: doc1)
        #expect(doc2.entries == grew.tail.parse(with: parser).entries)
        #expect(doc2.entries.map(\.message) == ["one", "two"])
    }
}

@Suite("LogStore")
struct StoreTests {
    @Test("Posts from any thread reach the store in order; repeats fold; the file has each line once")
    @MainActor
    func store() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "LogKitTests-\(UUID().uuidString)/App.log")
        let store = LogStore(fileURL: url)
        await Task.detached {
            store.post(.info, "started", source: "App")
            store.post(.warning, "slow", source: "Dolphin")
            store.post(.warning, "slow", source: "Dolphin")
        }.value
        for _ in 0..<50 where store.entries.count < 2 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(store.entries.map(\.message) == ["started", "slow"])
        #expect(store.entries[1].repeats == 2)

        store.flushFile()
        let written = try LogFiles.load(url, parser: LogKitFormat.parser).entries
        #expect(written.map(\.message) == ["started", "slow"])
        #expect(written.map(\.source) == ["App", "Dolphin"])
    }

    @Test("The file keeps a repeat whose level changed, how many times a line repeated, and the details")
    @MainActor
    func fileRepeatsAndDetails() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "LogKitTests-\(UUID().uuidString)/App.log")
        let store = LogStore(fileURL: url)
        for _ in 0..<3 { store.post(.info, "slow", source: "Dolphin") }
        store.post(.error, "slow", source: "Dolphin")
        store.post(.info, "ran", source: "Commands", date: Date(), detail: "defaults write a b\n  -bool true")
        store.post(.info, "tick", source: "App")
        store.post(.info, "tick", source: "App")
        store.flushFile()
        store.post(.info, "tick", source: "App")
        store.flushFile()
        let written = try LogFiles.load(url, parser: LogKitFormat.parser).entries
        #expect(written.map(\.message) == ["slow", "slow", "ran", "tick"])
        #expect(written.map(\.level) == [.info, .error, .info, .info])
        #expect(written.map(\.repeats) == [3, 1, 1, 3])
        #expect(written[2].detail == "defaults write a b\n  -bool true")
    }

    @Test("The file rotates once it's too big")
    @MainActor
    func rotation() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "LogKitTests-\(UUID().uuidString)")
        let store = LogStore(fileURL: folder.appending(path: "App.log"), maxFileBytes: 200)
        for index in 0..<20 { store.post(.info, "message number \(index)", source: "App") }
        store.flushFile()
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: "App.previous.log").path(percentEncoded: false)))
    }

    @Test("One line bigger than the limit doesn't rotate an empty file over the previous one")
    @MainActor
    func hugeLine() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "LogKitTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let previous = folder.appending(path: "App.previous.log")
        try "earlier session\n".write(to: previous, atomically: true, encoding: .utf8)
        let store = LogStore(fileURL: folder.appending(path: "App.log"), maxFileBytes: 200)
        store.post(.info, String(repeating: "x", count: 300), source: "App")
        store.flushFile()
        #expect(try String(contentsOf: previous, encoding: .utf8) == "earlier session\n")
        #expect(try LogFiles.load(folder.appending(path: "App.log"), parser: LogKitFormat.parser).entries.count == 1)
    }

    @Test("Memory keeps the newest entries only")
    @MainActor
    func limit() async throws {
        let store = LogStore(limit: 100)
        for index in 0..<250 { store.post(.info, "m\(index)", source: "App") }
        for _ in 0..<50 where store.entries.last?.message != "m249" { try await Task.sleep(for: .milliseconds(20)) }
        #expect(store.entries.count <= 100)
        #expect(store.entries.last?.message == "m249")
    }

    @Test("A line posted with its own time keeps it, its detail, and shows the date on another day")
    @MainActor
    func datedPost() async throws {
        let store = LogStore()
        let calendar = Calendar.current
        let earlier = calendar.date(from: DateComponents(year: 2026, month: 11, day: 5, hour: 11, minute: 43, second: 53))!
        store.post(.error, "exited", source: "web", date: earlier, detail: "code 137")
        store.post(.info, "now", source: "web", date: Date())
        for _ in 0..<50 where store.entries.count < 2 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(store.entries.first?.time == "11-05 11:43:53")
        #expect(store.entries.first?.detail == "code 137")
        #expect(store.entries.last?.time?.count == 8)
    }

    @Test("The store's metadata and insights reach its document and the viewer")
    @MainActor
    func insights() async throws {
        let store = LogStore()
        store.metadata = [LogMetadata("nginx:1.27", symbol: "shippingbox")]
        store.insights = [LogInsight(id: "restarts", level: .warning, title: "Restarted 4 times")]
        store.post(.info, "up", source: "")
        for _ in 0..<50 where store.entries.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(store.document.insights.map(\.id) == ["restarts"])
        let model = LogViewerModel(store: store)
        #expect(model.document?.insights.count == 1)
        #expect(model.document?.metadata.first?.label == "nginx:1.27")
    }

    @Test("Negative limit and maxFileBytes clamp safely; post supports default date with detail")
    @MainActor
    func negativeLimitAndDefaultDate() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "LogKitTests-\(UUID().uuidString)")
        let url = folder.appending(path: "App.log")
        let store = LogStore(fileURL: url, maxFileBytes: -10, limit: -5)
        #expect(store.limit == 1)
        store.post(.info, "first", source: "App", detail: "d1")
        store.post(.info, "second", source: "App", detail: "d2")
        store.flush()
        #expect(store.entries.count == 1)
        #expect(store.entries[0].message == "second")
        #expect(store.entries[0].detail == "d2")
    }

    @Test("Rotation flushes pending repeats to the old file instead of writing an orphaned repeat line")
    @MainActor
    func rotationFlushesPendingRepeats() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "LogKitTests-\(UUID().uuidString)")
        let current = folder.appending(path: "App.log")
        let previous = folder.appending(path: "App.previous.log")
        // Small enough that line 1 + repeat fits only if repeat stays in old file, and line 2 triggers rotation.
        let store = LogStore(fileURL: current, maxFileBytes: 60)
        store.post(.warning, "repeated warning message", source: "App")
        store.post(.warning, "repeated warning message", source: "App")
        store.post(.warning, "repeated warning message", source: "App")
        store.post(.error, "next line triggers rotation", source: "App")
        store.flushFile()

        let oldText = try String(contentsOf: previous, encoding: .utf8)
        let newText = try String(contentsOf: current, encoding: .utf8)
        #expect(oldText.contains("  (×3)"))
        #expect(!newText.hasPrefix("  (×"))
        let oldEntries = LogKitFormat.parser.parse(oldText).entries
        let newEntries = LogKitFormat.parser.parse(newText).entries
        #expect(oldEntries.count == 1 && oldEntries[0].repeats == 3)
        #expect(newEntries.count == 1 && newEntries[0].message == "next line triggers rotation")
    }

    @Test("Deallocating LogStore flushes pending repeats to disk")
    @MainActor
    func deinitFlushesRepeats() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "LogKitTests-\(UUID().uuidString)")
        let url = folder.appending(path: "App.log")
        do {
            let store = LogStore(fileURL: url)
            store.post(.info, "ping", source: "App")
            store.post(.info, "ping", source: "App")
            store.post(.info, "ping", source: "App")
            store.flush()
        }
        // Give the utility queue a moment to finish and release `store`'s writer.
        for _ in 0..<50 {
            if let text = try? String(contentsOf: url, encoding: .utf8), text.contains("  (×3)") { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let entries = try LogFiles.load(url, parser: LogKitFormat.parser).entries
        #expect(entries.count == 1 && entries[0].repeats == 3)
    }
}
