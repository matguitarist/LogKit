import SwiftUI

struct LogViewerHeader: View {
    @Bindable var model: LogViewerModel
    let metadata: [LogMetadata]
    let truncated: Bool
    let summary: LogSummary
    let shownCount: Int
    let totalCount: Int
    let hiddenCount: Int
    let headerAccessory: (() -> AnyView)?

    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 14) {
                // With an inspector open there's little room: the facts
                // become icons (named on hover) rather than "SM…".
                ViewThatFits(in: .horizontal) {
                    metadataRow(iconsOnly: false)
                    metadataRow(iconsOnly: true)
                }
                Spacer(minLength: 8)
                HStack(spacing: 8) { status }
                    .lineLimit(1)
                    .fixedSize()
            }
            .font(.callout)

            // One row when it fits; else the filters go under the levels, so
            // no level is cut off.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    levelChips
                    Spacer(minLength: 8)
                    filters
                }
                VStack(alignment: .leading, spacing: 8) {
                    ScrollView(.horizontal, showsIndicators: false) { levelChips }
                    HStack(spacing: 6) { filters }
                }
            }
            .fixedSize(horizontal: false, vertical: true)

            if summary.problemsHaveSources {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        Text("Problems:", bundle: .module).font(.callout.bold()).foregroundStyle(.secondary)
                        ForEach(summary.problems, id: \.self) { problem in
                            problemChip(problem)
                        }
                    }
                }
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var levelChips: some View {
        HStack(spacing: 6) {
            ForEach(LogLevel.allCases, id: \.self) { level in
                levelChip(level, count: summary.counts[level, default: 0])
            }
        }
        .fixedSize()
    }

    @ViewBuilder
    private var filters: some View {
        if summary.sources.count > 1 {
            sourceMenu
        }
        if let source = model.filter.source {
            Button {
                model.filter.source = nil
            } label: {
                Label(String(localized: "Source: \(source.isEmpty ? "—" : source)", bundle: .module), systemImage: "xmark.circle.fill")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        regexToggle
        Toggle(String(localized: "Hide Repeats", bundle: .module), isOn: $model.filter.collapseRepeats)
            .toggleStyle(.checkbox)
            .controlSize(.small)
            .lineLimit(1)
            .help(model.filter.repeatLimit.map {
                String(localized: "Show a message logged again and again once, and hide messages logged more than \($0) times", bundle: .module)
            } ?? String(localized: "Show a message logged again and again once, with how many times", bundle: .module))
        countSummary
    }

    private var sourceMenu: some View {
        let menuLabel: String = switch model.filter.source {
        case nil: String(localized: "All Sources", bundle: .module)
        case "": "—"
        case let source?: source
        }
        return Menu {
            Button(String(localized: "All Sources", bundle: .module)) { model.filter.source = nil }
            Divider()
            ForEach(summary.sources, id: \.self) { source in
                Toggle(source, isOn: Binding(get: { model.filter.source == source },
                                             set: { model.filter.source = $0 ? source : nil }))
            }
        } label: {
            Text(menuLabel)
        }
        .fixedSize()
        .controlSize(.small)
        .help(String(localized: "Show the messages from one source only", bundle: .module))
    }

    private var regexToggle: some View {
        let invalid = model.filter.useRegex && !model.filter.isQueryValid
        return Toggle(isOn: $model.filter.useRegex) {
            Text(verbatim: ".*")
                .font(.system(.caption, design: .monospaced).weight(.semibold))
                .foregroundStyle(invalid ? Color.red : .primary)
        }
        .toggleStyle(.button)
        .controlSize(.small)
        .accessibilityLabel(Text("Regular Expression", bundle: .module))
        .help(invalid
              ? String(localized: "Invalid regular expression — matching literally", bundle: .module)
              : String(localized: "Match using a regular expression. Without it, prefix a word with - to exclude it.", bundle: .module))
    }

    private func metadataRow(iconsOnly: Bool) -> some View {
        HStack(spacing: 14) {
            ForEach(metadata, id: \.self) { item in
                Label(item.label, systemImage: item.symbol)
                    .labelStyle(iconsOnly ? AnyLabelStyle(.iconOnly) : AnyLabelStyle(.titleAndIcon))
                    .lineLimit(1)
                    .fixedSize()
                    .help(item.label)
            }
            if let headerAccessory { headerAccessory() }
        }
    }

    private func formattedTime(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(date: .omitted, time: .standard, locale: locale))
    }

    @ViewBuilder
    private var status: some View {
        if let mark = model.clearMark {
            Text("Cleared at \(formattedTime(mark.date)) · \(hiddenCount) earlier messages hidden", bundle: .module)
                .foregroundStyle(.secondary)
            Button(String(localized: "Show All", bundle: .module)) { model.showAll() }
                .controlSize(.small)
        } else if truncated {
            Text("Showing the end of a long log", bundle: .module).foregroundStyle(.secondary)
        } else if let lastModified = model.lastModified {
            Text("Updated \(formattedTime(lastModified))", bundle: .module)
                .foregroundStyle(.secondary)
        }
    }

    /// "1,204 messages", or "12 of 1,204 messages" with a way back when a filter hides some.
    @ViewBuilder
    private var countSummary: some View {
        if model.filter.narrows(model.defaultFilter) {
            Text("\(shownCount) of \(totalCount) messages", bundle: .module)
                .font(.caption).foregroundStyle(.secondary).monospacedDigit().fixedSize()
            Button(String(localized: "Show All Messages", bundle: .module)) {
                model.filter = model.filter.reset(to: model.defaultFilter)
            }
            .controlSize(.small)
            .help(String(localized: "Show every level the log starts with, from every source, without the search", bundle: .module))
        } else {
            Text("\(totalCount) messages", bundle: .module)
                .font(.caption).foregroundStyle(.secondary).monospacedDigit().fixedSize()
        }
    }

    private func levelChip(_ level: LogLevel, count: Int) -> some View {
        let isOn = model.filter.levels.contains(level)
        return Button {
            if isOn { model.filter.levels.remove(level) } else { model.filter.levels.insert(level) }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: level.symbol)
                Text(verbatim: "\(level.title) \(count)").monospacedDigit()
            }
            .font(.callout.weight(.medium))
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .background(isOn ? level.color.opacity(0.2) : Color.clear, in: Capsule())
            .overlay(Capsule().strokeBorder(level.color.opacity(isOn ? 0.6 : 0.25)))
            .foregroundStyle(isOn ? level.color : .secondary)
        }
        .buttonStyle(.plain)
        .help(isOn ? String(localized: "Hide \(level.title) messages", bundle: .module)
                   : String(localized: "Show \(level.title) messages", bundle: .module))
    }

    private func problemChip(_ problem: LogSummary.Problem) -> some View {
        let isOn = model.filter.source == problem.source
        return Button {
            model.filter.source = isOn ? nil : problem.source
        } label: {
            HStack(spacing: 4) {
                Image(systemName: problem.worst.symbol)
                Text(verbatim: "\(problem.title) (\(problem.count))")
            }
            .font(.callout)
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .background(problem.worst.color.opacity(isOn ? 0.35 : 0.15), in: Capsule())
            .foregroundStyle(problem.worst.color)
        }
        .buttonStyle(.plain)
        .help(String(localized: "Show only \(problem.title)", bundle: .module))
    }
}

/// A label style chosen at run time.
private struct AnyLabelStyle: LabelStyle {
    private let make: (Configuration) -> AnyView
    init(_ style: some LabelStyle) { make = { AnyView(style.makeBody(configuration: $0)) } }
    func makeBody(configuration: Configuration) -> some View { make(configuration) }
}
