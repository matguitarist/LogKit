# Fix log

## 2026-12-09 Copy Log File did nothing on some logs

Symptom: Copy Log File left the pasteboard unchanged for a log with Latin-1 or Windows bytes, and froze the window on a big file.
Cause: the viewer read the whole file on the main actor with `String(contentsOf:encoding: .utf8)`, which fails on any byte that isn't UTF-8, behind `try?`.
Fix: Copy Log File reads with `LogFiles.readTail` off the main actor, up to the source's `maxBytes` (8 MB), with odd bytes replaced as the viewer shows them, and shows an alert when the file can't be read.
Rule: read files people pick or apps write off the main actor, with a size limit and a lossy decoding; strict UTF-8 is for files the app wrote itself.

## 2026-12-09 ⌘C did nothing on selected rows

Symptom: selecting rows and pressing ⌘C left the pasteboard as it was, though the README promises "Copy selected lines"; only the context menu's Copy worked.
Cause: a SwiftUI `List` with a selection doesn't answer the Copy command by itself, and the viewer gave it no `onCopyCommand`.
Fix: the list answers Copy with `LogViewerModel.selectionText`, the selected rows as shown (repeat counts and details included).
Rule: a list whose rows can be selected answers Edit > Copy (⌘C) through `onCopyCommand`; a context-menu Copy is not a substitute.

## 2026-12-09 Export Log could delete the file it was asked to replace

Symptom: Export Log… over an existing file whose copy then failed (a read error, a full disk) left nothing at the destination and said nothing.
Cause: the viewer removed the destination first, then copied, with `try?` on both.
Fix: `LogFiles.export(_:to:)` copies to a hidden file beside the destination and swaps it in with `replaceItemAt`; the viewer shows the error in an alert.
Rule: replace a file by writing the new one next to it and swapping, never by deleting first; and never `try?` a step the person is waiting on.

## 2026-12-09 One huge line erased the previous session's log

Symptom: after a tool printed one line bigger than `maxFileBytes` at the start of a session, `<App>.previous.log` was empty.
Cause: `LogFileWriter` rotated whenever size + line > limit, even with an empty file, moving that empty file over `.previous.log`.
Fix: rotate only when the current file holds something.
Rule: before rotating or replacing a file, check that the move keeps more than it throws away.

## 2026-12-09 The log file lost repeats, level changes and details

Symptom: `LogStore`'s file showed "slow" once where the viewer showed "slow ×40", an error logged right after a warning with the same text was missing, and no detail ever reached the file.
Cause: `LogFileWriter` skipped any message equal to the last one from the same source, whatever its level, kept no count, and took no detail.
Fix: the writer folds only an identical line (level, source, message, detail), writes "  (×N)" under it when the run ends or on `flushFile()`, and writes details as "  │ " lines; `LogKitFormat.parser` (and the new `LogKitFormat.parser(finish:)`) reads both back into `repeats` and `detail`.
Rule: when two copies of a log fold repeats (memory and file), they must fold on the same key and both keep the count.

## 2026-12-09 A message in brackets read back with a source

Symptom: `post(.info, "[Steam] connected", source: "")` showed in the log file viewer as source "Steam", message "connected".
Cause: LogKit's format writes the source as "[Source] " and omits it when empty, so a message starting with "[" looked like a source.
Fix: `LogKitFormat.line` writes an empty "[] " source before such a message; `parseLine` already reads "[]" as no source.
Rule: a format whose optional field is recognized by its delimiter must mark the field as empty whenever the next text starts with that delimiter.

## 2026-12-09 The "—" problem chip showed nothing

Symptom: a log whose problems have no source showed a "— (3)" chip; clicking it gave "No Matching Messages".
Cause: `LogSummary` stored the display name "—" as `Problem.source`, and the chip filtered on that name, which no entry has.
Fix: `Problem.source` is the entries' real source ("" when none); the new `Problem.title` gives "—" for the view.
Rule: keep the value a filter matches apart from the text shown for it; never put a placeholder into a field used as a key.

## 2026-12-09 Clear stopped working on a big log file

Symptom: on a log over 8 MB (read from its end only), Clear worked until the next message, then every earlier message came back.
Cause: a file's `ClearMark` identified the session by the first message read and hid the first N entries; reading only the tail moves both as the file grows.
Fix: `ClearMark(file:tail:)` remembers the byte offset of the end of the last line read, the 64 bytes before it and the file's number; `apply(to:tail:file:parser:)` shows what was written after it, and treats a shorter file or other bytes there as a new session. The viewer reads files as a `LogFileTail` (`LogFiles.tail(of:)`).
Rule: mark a place in a file by its byte offset (checked against the bytes there), never by counting entries or by the first line of a window that moves.

## 2026-12-09 A message logged again after Clear never showed

Symptom: in an app's own log, Clear (⌘K) then the same warning logged again: the viewer stayed on "Log Cleared".
Cause: `LogStore` folds a repeat into the last entry (×2), and that entry's id was at or below the Clear mark, so it stayed hidden.
Fix: `LogViewerModel.clear()` calls the new `LogStore.endRepeats()`, so the next message starts a new entry.
Rule: when a mark hides entries by id, nothing may change those hidden entries afterwards; new data gets a new id.

## 2026-12-09 Another file showed the old file's messages

Symptom: picking a file that can't be read (from the Log File menu or Open Log File…) kept showing the previous file's messages, with its "Cleared at" line.
Cause: `LogViewerModel.fileURL`'s didSet reset the raw document but not `cleared` (the shown copy) nor `clearMark`, and a failed read never replaces them.
Fix: changing `fileURL` resets the shown document, its summary, the load error and the Clear mark.
Rule: when the thing a view shows changes, reset every cache derived from the old one at the same place, not only the source.

## 2026-12-22 LogViewer recomputed store summaries on the main actor

Symptom: `LogViewer` still filtered Clear and computed `LogSummary` across 20,000 entries on `@MainActor` on every store update despite `updateDisplay()`.
Cause: `LogViewer.body` read `model.document`, `model.summary`, `model.shownEntries`, and `model.hiddenCount`, each falling back synchronously to `storeState(store)`.
Fix: `LogViewer` reads only O(1) flags and off-main `Displayed` snapshots; `updateDisplay()` computes entries, summary, counts, and problem presence off `@MainActor` and populates `storeCache`.
Rule: never call synchronous fallback getters from a SwiftUI view body when an off-main snapshot pipeline owns the work.

## 2026-12-22 LogFileTail.updated() could spike RAM or wipe buffered data

Symptom: a 200 MB burst read all 200 MB into RAM before trimming to `maxBytes`, and trimming a slice with no newline wiped the entire buffer.
Cause: `updated()` called `readToEnd()` without checking `size - endOffset > maxBytes` and defaulted `lineStart` to `endIndex` when no `0x0A` existed in the tail slice.
Fix: delegate directly to `LogFiles.tail` when growth exceeds `maxBytes` (and cap reads to `maxBytes + 1`), and keep the last `maxBytes` slice when no newline is present.
Rule: bound every incremental read to the target window before allocating, and never discard data when a delimiter is absent.

## 2026-12-22 Clear banner stayed stuck after rotation and missed pending store messages

Symptom: replacing a cleared file left `"Cleared at … · 0 earlier messages hidden"` visible, rapid Clear→Show All could race, and messages posted just before Clear on a `LogStore` appeared after Clear.
Cause: `updateCleared()` ignored `nil` from `mark.apply`, didn't verify `clearMark`/`fileURL` after `await`, and `clear()` didn't flush the `LogStore` inbox before recording `lastID`.
Fix: reset `clearMark = nil` when `mark.apply` returns `nil`, guard state identity after `await`, and call `store.flush()` before creating `ClearMark(lastID:)`.
Rule: validate captured state after every `await`, clear expired marks explicitly, and drain pending queues before taking a watermark.

## 2026-12-22 LogFileWriter could orphan a repeat count after rotation and misparse multiline prefixes

Symptom: rotating right before writing `"  (×N)"` placed the repeat line at line 1 of the new log file, and multiline messages starting with `"  │ "` or `"  (×"` were misread as details or repeats.
Cause: `writeRepeats()` went through `append()` with rotation enabled, and `LogKitFormat.line` did not escape continuation lines that matched its extra-line prefixes.
Fix: write pending repeat counts with rotation disabled (and flush in `deinit`/`close`), retry write errors after reopening, and escape conflicting continuation lines with `"  \\ "`.
Rule: keep metadata lines attached to their parent record across rotation boundaries, and escape any format-reserved line prefix on continuation lines.

## 2026-12-24 Clear and choosing a source turned off Follow Live

Symptom: after Clear (⌘K) in a log file, "New messages appear here as they're logged" stayed on screen and none ever did; choosing a source stopped following too.
Cause: the viewer took the newest row's `onDisappear` for the person scrolling away. The row also goes when Clear, a filter or a new session changes the rows, and when the viewer closes, and a file is only read again while Follow Live is on.
Fix: `LogViewerModel.rowDisappeared(_:)` pauses only when the viewer is still on screen, the row is still the newest one shown, and it hasn't come back 50 ms later.
Rule: a row's `onDisappear` says the row is gone, not why; before treating it as scrolling, check that the row still belongs to the list and the list to the screen.

## 2026-12-24 Follow Live stopped short of the newest messages

Symptom: messages added to a long log stayed below the bottom of the list, and coming back to the log's page showed its start.
Cause: `scrollTo` ran in the same update that added the rows, before the list had them and knew their heights; and on coming back, the newest message hadn't changed, so nothing asked to scroll.
Fix: the viewer scrolls again 100 ms later, and when its list appears.
Rule: scroll to a new row after the list has laid it out, and set the starting position when a view appears, not only when its data changes.
