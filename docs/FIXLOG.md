# Fix log

## 2026-12-09 Another file showed the old file's messages

Symptom: picking a file that can't be read (from the Log File menu or Open Log File…) kept showing the previous file's messages, with its "Cleared at" line.
Cause: `LogViewerModel.fileURL`'s didSet reset the raw document but not `cleared` (the shown copy) nor `clearMark`, and a failed read never replaces them.
Fix: changing `fileURL` resets the shown document, its summary, the load error and the Clear mark.
Rule: when the thing a view shows changes, reset every cache derived from the old one at the same place, not only the source.
