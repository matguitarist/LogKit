import SwiftUI

struct LogRow: View {
    let entry: LogEntry
    let sourceColor: Color
    let onSourceTap: (String) -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if let time = entry.time {
                Text(verbatim: time).foregroundStyle(.tertiary)
            }
            Text(verbatim: entry.displayCode)
                .font(.system(.caption, design: .monospaced).weight(.bold))
                .foregroundStyle(entry.level == .info ? Color.secondary : entry.level.color)
                .frame(minWidth: 44, alignment: .leading)
                .fixedSize(horizontal: true, vertical: false)
            if !entry.source.isEmpty {
                Button(entry.source) { onSourceTap(entry.source) }
                    .buttonStyle(.plain)
                    .foregroundStyle(sourceColor)
                    .fontWeight(.semibold)
                    .lineLimit(1)
                    .frame(width: 140, alignment: .leading)
                    .help(String(localized: "Show only \(entry.source)", bundle: .module))
            }
            Text(verbatim: entry.message)
                .foregroundStyle(entry.level.color)
                .frame(maxWidth: .infinity, alignment: .leading)
            if entry.repeats > 1 {
                Text(verbatim: "×\(entry.repeats)")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .background(.quaternary, in: Capsule())
            }
        }
        .font(.system(.callout, design: .monospaced))
        .padding(.vertical, 1)
    }
}
