import SwiftUI

/// Findings in plain words, each with a way to act on it.
struct InsightsPanel: View {
    let insights: [LogInsight]
    let title: String
    @Binding var expanded: Bool
    let actions: ((LogInsight) -> AnyView)?
    let showSource: (String) -> Void

    var body: some View {
        if !insights.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                DisclosureGroup(isExpanded: $expanded) {
                    // Scrolls when long, so a few findings don't push the messages out of the window.
                    ViewThatFits(in: .vertical) {
                        rows
                        ScrollView { rows }
                    }
                    .frame(maxHeight: 180)
                    .padding(.top, 6)
                } label: {
                    Label(String(localized: "\(title) (\(insights.count))", bundle: .module), systemImage: "lightbulb")
                        .font(.headline)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.bar)
            Divider()
        }
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(insights) { insight in
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: insight.level.symbol)
                        .foregroundStyle(insight.level.color)
                        .frame(width: 18)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: insight.title).fontWeight(.semibold)
                        if !insight.detail.isEmpty {
                            Text(verbatim: insight.detail).font(.callout).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: 8)
                    Group {
                        if let actions {
                            actions(insight)
                        } else if let source = insight.source {
                            Button(String(localized: "Show Messages", bundle: .module)) { showSource(source) }
                        }
                    }
                    .fixedSize()
                }
            }
        }
    }
}
