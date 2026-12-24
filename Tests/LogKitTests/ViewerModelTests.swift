import Foundation
import Testing
@testable import LogKitUI

@Suite("Viewer model")
@MainActor
struct ViewerModelTests {
    @Test("A store with nothing logged yet has no document, so the viewer shows the app's empty state")
    func emptyStore() async throws {
        let store = LogStore()
        let model = LogViewerModel(store: store)
        #expect(model.document == nil)
        store.post(.info, "started", source: "App")
        for _ in 0..<50 where store.entries.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(model.document?.entries.map(\.message) == ["started"])
        // After Clear the log is there, only emptied: the viewer says "Log Cleared".
        model.clear()
        #expect(model.document?.entries.isEmpty == true)
    }

    @Test("Picking another file stops showing the old file's messages, even when the new one can't be read")
    func switchToUnreadableFile() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "LogKitTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let first = folder.appending(path: "a.log")
        try "[00:00:01 INFO A] one\n[00:00:02 INFO A] two\n".write(to: first, atomically: true, encoding: .utf8)
        let model = LogViewerModel(file: LogFileSource(files: [.init("A", url: first)], parser: BracketLogParser()))
        await model.reload()
        #expect(model.document?.entries.count == 2)
        model.clear()
        #expect(model.clearMark != nil)
        let unreadable = folder.appending(path: "folder.log")   // a folder: it has a date but can't be read
        try FileManager.default.createDirectory(at: unreadable, withIntermediateDirectories: true)
        model.fileURL = unreadable
        #expect(model.document == nil)
        #expect(model.clearMark == nil)
        await model.reload()
        #expect(model.document == nil)
        #expect(model.loadError != nil)
    }

    @Test("After Clear, the same message logged again shows instead of folding into a hidden one")
    func repeatAfterClear() async throws {
        let store = LogStore()
        let model = LogViewerModel(store: store)
        store.post(.warning, "slow", source: "Dolphin")
        for _ in 0..<50 where store.entries.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        model.clear()
        store.post(.warning, "slow", source: "Dolphin")
        for _ in 0..<50 where store.entries.count < 2 && store.entries.first?.repeats == 1 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(model.document?.entries.map(\.message) == ["slow"])
        #expect(model.hiddenCount == 1)
    }

    @Test("Clear still hides the same messages once a big file is read from its end only")
    func clearBigFile() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "LogKitTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "big.log")
        try (0..<100).map { "[00:00:00 INFO A] line \($0)\n" }.joined().write(to: url, atomically: false, encoding: .utf8)
        let model = LogViewerModel(file: LogFileSource(files: [.init("Big", url: url)], parser: BracketLogParser(), maxBytes: 300))
        await model.reload()
        #expect(model.document?.truncated == true)
        model.clear()
        try await Task.sleep(for: .milliseconds(50))
        #expect(model.document?.entries.isEmpty == true)
        // More lines: the part read now starts later, with another first message.
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("[00:00:01 INFO A] new 1\n[00:00:02 INFO A] new 2\n".utf8))
        try handle.close()
        await model.reload()
        #expect(model.document?.entries.map(\.message) == ["new 1", "new 2"])

        // A new session written over the file shows in full.
        try "[00:00:03 INFO A] fresh\n".write(to: url, atomically: false, encoding: .utf8)
        await model.reload()
        #expect(model.document?.entries.map(\.message) == ["fresh"])
    }

    @Test("What the viewer shows follows the log, the filter, Clear and the order")
    func shownFollowsChanges() async throws {
        let store = LogStore()
        let model = LogViewerModel(store: store)
        store.post(.info, "a", source: "App")
        store.post(.warning, "b", source: "Dolphin")
        for _ in 0..<50 where store.entries.count < 2 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(model.shownEntries.map(\.message) == ["a", "b"])
        #expect(model.summary.counts[.warning] == 1)
        model.filter.source = "Dolphin"
        #expect(model.shownEntries.map(\.message) == ["b"])
        model.filter.source = nil
        store.post(.warning, "b", source: "Dolphin")
        store.post(.error, "c", source: "App")
        for _ in 0..<50 where store.entries.count < 3 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(model.shownEntries.map(\.message) == ["a", "b", "c"])
        #expect(model.shownEntries[1].repeats == 2)
        #expect(model.summary.counts[.warning] == 2)
        model.newestFirst = true
        #expect(model.shownEntries.map(\.message) == ["c", "b", "a"])
        model.clear()
        #expect(model.shownEntries.isEmpty)
        #expect(model.summary.counts.isEmpty)
        #expect(model.hiddenCount == 3)
        store.metadata = [LogMetadata("v1", symbol: "tag")]
        #expect(model.document?.metadata.first?.label == "v1")
        model.showAll()
        #expect(model.shownEntries.count == 3)

        // The same rows, computed off the main actor for the view.
        model.filter.levels = [.error]
        await model.updateDisplay()
        #expect(model.displayed?.entries.map(\.message) == ["c"])
        #expect(model.displayed?.summary.counts[.warning] == 2)
    }

    @Test("A file's rows and summary follow a reload")
    func fileShownFollowsReload() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "LogKitTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "a.log")
        try "[00:00:01 WARN A] one\n".write(to: url, atomically: false, encoding: .utf8)
        let model = LogViewerModel(file: LogFileSource(files: [.init("A", url: url)], parser: BracketLogParser()))
        await model.reload()
        #expect(model.shownEntries.map(\.message) == ["one"])
        try "[00:00:01 WARN A] one\n[00:00:02 ERROR B] two\n".write(to: url, atomically: false, encoding: .utf8)
        await model.reload()
        #expect(model.shownEntries.map(\.message) == ["one", "two"])
        #expect(model.summary.problems.map(\.source) == ["B", "A"])
        await model.updateDisplay()
        #expect(model.displayed?.entries.count == 2)
    }

    @Test("Earlier sessions and which named files exist are listed once per reload, not on every redraw")
    func fileList() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "LogKitTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func make(_ name: String, _ time: Double) throws {
            let url = folder.appending(path: name)
            try "[00:00:01 INFO A] x\n".write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: time)], ofItemAtPath: url.path(percentEncoded: false))
        }
        try make("latest.log", 3000)
        try make("s1.log", 1000)
        try make("s2.log", 2000)
        let crash = folder.appending(path: "crash.log")
        let model = LogViewerModel(file: LogFileSource(files: [.init("Latest", url: folder.appending(path: "latest.log")),
                                                               .init("Crash", url: crash)],
                                                       folder: folder, parser: BracketLogParser()))
        #expect(model.sessions.map(\.lastPathComponent) == ["s2.log", "s1.log"])
        #expect(model.fileExists(folder.appending(path: "latest.log")))
        #expect(!model.fileExists(crash))
        try make("s3.log", 2500)
        try make("crash.log", 2600)
        #expect(model.sessions.count == 2)          // cached until the next reload
        await model.reload()
        #expect(model.sessions.map(\.lastPathComponent) == ["s3.log", "s2.log", "s1.log"])
        #expect(model.fileExists(crash))
    }

    @Test("Newest first shows the latest message at the top")
    func newestFirst() async throws {
        let store = LogStore()
        let model = LogViewerModel(store: store)
        store.post(.info, "first", source: "App")
        store.post(.info, "second", source: "App")
        for _ in 0..<50 where store.entries.count < 2 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(model.shownEntries.map(\.message) == ["first", "second"])
        model.newestFirst = true
        #expect(model.shownEntries.map(\.message) == ["second", "first"])
    }

    @Test("Replacing a cleared file resets clearMark so no stale Cleared banner stays")
    func clearMarkResetsOnFileReplacement() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "LogKitTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "app.log")
        try "[00:00:01 INFO A] session 1\n".write(to: url, atomically: false, encoding: .utf8)
        let model = LogViewerModel(file: LogFileSource(files: [.init("App", url: url)], parser: BracketLogParser()))
        await model.reload()
        model.clear()
        try await Task.sleep(for: .milliseconds(50))
        #expect(model.clearMark != nil)
        #expect(model.document?.entries.isEmpty == true)

        // Overwrite with a new session: clearMark must clear itself.
        try "[00:00:05 INFO A] session 2\n".write(to: url, atomically: false, encoding: .utf8)
        await model.reload()
        #expect(model.clearMark == nil)
        #expect(model.document?.entries.map(\.message) == ["session 2"])
    }

    @Test("Rapid Clear then Show All does not get overwritten by stale off-main Clear")
    func rapidClearThenShowAll() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "LogKitTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "app.log")
        try (0..<200).map { "[00:00:01 INFO A] line \($0)\n" }.joined().write(to: url, atomically: false, encoding: .utf8)
        let model = LogViewerModel(file: LogFileSource(files: [.init("App", url: url)], parser: BracketLogParser()))
        await model.reload()
        model.clear()
        model.showAll()
        try await Task.sleep(for: .milliseconds(80))
        #expect(model.clearMark == nil)
        #expect(model.document?.entries.count == 200)
    }

    @Test("Clearing a LogStore flushes pending inbox messages so pre-clear lines stay hidden")
    func clearFlushesPendingInbox() async throws {
        let store = LogStore()
        let model = LogViewerModel(store: store)
        // Post and immediately clear before the async inbox flush Task executes.
        store.post(.info, "before clear 1", source: "App")
        store.post(.info, "before clear 2", source: "App")
        model.clear()
        store.post(.info, "after clear", source: "App")
        for _ in 0..<50 where store.entries.count < 3 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(model.document?.entries.map(\.message) == ["after clear"])
        #expect(model.hiddenCount == 2)
    }

    @Test("Follow Live detects same-second appends even when modificationDate is unchanged")
    func sameSecondAppendDetected() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "LogKitTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "live.log")
        let fixedDate = Date(timeIntervalSince1970: 1_800_000_000)
        try "[00:00:01 INFO A] one\n".write(to: url, atomically: false, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: fixedDate], ofItemAtPath: url.path(percentEncoded: false))

        let model = LogViewerModel(file: LogFileSource(files: [.init("Live", url: url)], parser: BracketLogParser()))
        await model.reload(force: true)
        #expect(model.document?.entries.map(\.message) == ["one"])

        // Append and restore the exact same modificationDate (1s timestamp granularity simulation).
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("[00:00:01 INFO A] two\n".utf8))
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: fixedDate], ofItemAtPath: url.path(percentEncoded: false))

        await model.reload(force: false)
        #expect(model.document?.entries.map(\.message) == ["one", "two"])
    }

    /// A viewer on screen, showing `count` messages and following the newest.
    private func following(_ count: Int) async throws -> (store: LogStore, model: LogViewerModel, latest: LogEntry.ID) {
        let store = LogStore()
        let model = LogViewerModel(store: store)
        for index in 0..<count { store.post(index == 0 ? .warning : .info, "line \(index)", source: index == 0 ? "Mod" : "Game") }
        store.flush()
        model.isShown = true
        await model.updateDisplay()
        let latest = try #require(model.latestShownID)
        model.rowAppeared(latest)
        return (store, model, latest)
    }

    @Test("Scrolling away from the newest message pauses Follow Live")
    func scrollingAwayPauses() async throws {
        let (_, model, latest) = try await following(5)
        await model.rowDisappeared(latest)
        #expect(!model.followLive)
        #expect(!model.isLatestVisible)
    }

    @Test("Clear and choosing a source keep following, though the newest row goes away")
    func changingRowsKeepsFollowing() async throws {
        let (store, model, latest) = try await following(5)
        model.filter.source = "Mod"
        await model.updateDisplay()
        await model.rowDisappeared(latest)
        #expect(model.followLive)
        model.filter.source = nil
        model.clear()
        await model.updateDisplay()
        #expect(model.latestShownID == nil)
        await model.rowDisappeared(latest)
        #expect(model.followLive)
        store.post(.info, "after", source: "Game")
        store.flush()
        await model.updateDisplay()
        #expect(model.displayed?.entries.map(\.message) == ["after"])
    }

    @Test("Closing the viewer keeps following for when it opens again")
    func closingKeepsFollowing() async throws {
        let (_, model, latest) = try await following(5)
        async let left: Void = model.rowDisappeared(latest)
        model.isShown = false   // the viewer's onDisappear, after its rows'
        await left
        #expect(model.followLive)
    }

    @Test("A newest row that comes right back keeps following")
    func rowComingBackKeepsFollowing() async throws {
        let (_, model, latest) = try await following(5)
        let left = Task { await model.rowDisappeared(latest) }
        while model.visibleLatestID != nil { await Task.yield() }
        model.rowAppeared(latest)
        await left.value
        #expect(model.followLive)
    }

    @Test("Jump to next and previous problem navigates warnings, errors, and critical entries and pauses Follow Live")
    func problemNavigation() async throws {
        let store = LogStore()
        let model = LogViewerModel(store: store)
        store.post(.info, "ok 1", source: "App")
        store.post(.warning, "warn 1", source: "App")
        store.post(.info, "ok 2", source: "App")
        store.post(.error, "err 1", source: "App")
        store.post(.critical, "crit 1", source: "App")
        store.post(.info, "ok 3", source: "App")
        store.flush()
        await model.updateDisplay()

        let ids = store.entries.map(\.id)
        #expect(model.hasShownProblems)
        #expect(model.followLive)

        #expect(model.jumpToNextProblem() == ids[1])
        #expect(model.selection == [ids[1]])
        #expect(!model.followLive)   // jumped away from latest entry
        #expect(model.scrollRequest?.entryID == ids[1])

        #expect(model.jumpToNextProblem() == ids[3])
        #expect(model.jumpToNextProblem() == ids[4])
        #expect(model.jumpToNextProblem() == ids[1])   // wraps around

        #expect(model.jumpToPreviousProblem() == ids[4])   // wraps backward
        #expect(model.jumpToPreviousProblem() == ids[3])

        // No problems when filtered out
        model.filter.levels = [.info]
        await model.updateDisplay()
        #expect(!model.hasShownProblems)
        #expect(model.jumpToNextProblem() == nil)
        #expect(model.jumpToPreviousProblem() == nil)
    }
}

@Suite("Entry details")
@MainActor
struct EntryDetailTests {
    let entries = [
        LogEntry(id: 0, time: "14:05:09", level: .info, source: "Preferences", message: "Set com.apple.dock autohide to true",
                 detail: "defaults write com.apple.dock \"autohide\" -bool true"),
        LogEntry(id: 1, time: "14:05:10", level: .error, source: "Commands", message: "Command failed"),
    ]

    @Test("Search finds a message by what's behind it")
    func search() {
        #expect(LogFilter(query: "defaults write").apply(to: entries).map(\.id) == [0])
    }

    @Test("Copy puts the detail under its message, indented")
    func text() {
        #expect(LogDocument.text(of: entries) == """
            14:05:09 INFO [Preferences] Set com.apple.dock autohide to true
                defaults write com.apple.dock "autohide" -bool true
            14:05:10 ERROR [Commands] Command failed
            """)
    }

    @Test("⌘C copies the selected rows as shown, with their repeat counts and details")
    func copySelection() async throws {
        let store = LogStore()
        let model = LogViewerModel(store: store)
        #expect(model.selectionText.isEmpty)
        store.post(.info, "one", source: "App", date: Date(), detail: "the detail")
        store.post(.warning, "two", source: "App")
        store.post(.info, "three", source: "App")
        for _ in 0..<50 where store.entries.count < 3 { try await Task.sleep(for: .milliseconds(20)) }
        let ids = store.entries.map(\.id)
        model.selection = [ids[2], ids[0]]
        let time = try #require(store.entries.first?.time), last = try #require(store.entries.last?.time)
        #expect(model.selectionText == "\(time) INFO [App] one\n    the detail\n\(last) INFO [App] three")
        model.newestFirst = true
        #expect(model.selectionText.hasPrefix("\(last) INFO [App] three"))
    }

    @Test("The entry inspector gets the selected entries, in log order")
    func selection() async throws {
        let store = LogStore()
        let model = LogViewerModel(store: store)
        #expect(model.selectedEntries.isEmpty)
        for message in ["one", "two", "three"] { store.post(.info, message, source: "App") }
        for _ in 0..<50 where store.entries.count < 3 { try await Task.sleep(for: .milliseconds(20)) }
        let ids = store.entries.map(\.id)
        model.selection = [ids[2], ids[0]]
        #expect(model.selectedEntries.map(\.message) == ["one", "three"])
    }
}
