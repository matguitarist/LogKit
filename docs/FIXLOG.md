# Fix log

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
