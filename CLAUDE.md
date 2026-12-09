# LogKit

The log viewer shared by my Mac apps (Starseed, Tadpole, Attic, AM2R Launcher
Plus, UnbloatMyMac and the next ones). A change here reaches every app at its
next package update, so keep the API stable and additive.

Shared rules for how every project is laid out and named:
@~/.claude/project-layout.md

## Layout

- `Sources/LogKit/` no SwiftUI: `LogEntry` (levels, entries, metadata, insights,
  documents), `LogParser` (protocol, `LineLogParser`, `BracketLogParser`,
  `LogKitFormat`, which also reads details and repeat counts), `LogFiles`
  (tail, sessions, export), `LogFileTail` (bytes read and their offset, read on
  from for Follow Live), `LogFilter` (filter, summary, Clear by byte offset),
  `LogStore` (the app's own log, thread-safe, rotating file).
- `Sources/LogKitUI/` `LogViewerModel` (state, loading, watching) and
  `LogViewer` (the view and `LogViewerOptions`). Strings in
  `Resources/Localizable.xcstrings`, English, French, German, Spanish,
  Brazilian Portuguese and Simplified Chinese (the languages the apps ship).
- `Tests/LogKitTests/` Swift Testing, for everything in LogKit.

## Rules

- Anything app-specific stays in the app: its parser, insights, actions,
  banner and inspector reach the viewer through `LogViewerOptions`.
- Every user-facing string uses `bundle: .module` and gets a translation in
  every language above (`LocalizationTests` checks).
- Colors are system colors (`LogLevel.color`); no hard-coded grays.
- Parsing is fast on 50,000 lines: no Regex per line, split by bytes (CRLF).
- Nothing heavy in a view's body: filtering, counting, listing folders and
  reading files run off the main actor and are cached by what they depend on.
- Bugs get a failing test first and an entry in `docs/FIXLOG.md`.
- Add a test for every change in LogKit. `swift build && swift test` pass,
  then CI on macOS.
- Release: tag `x.y.z` and push the tag; apps use `from:`.

## Git

Commit after each working change, with a message that says what an app can now do.
