import SwiftUI

/// What an app adds to the viewer. Every part is optional.
public struct LogViewerOptions {
    /// Shown when there's no log yet, with the app's actions ("Launch the Game").
    public var emptyTitle: String
    public var emptyMessage: String
    public var emptyActions: (() -> AnyView)?
    /// The insights panel's title: "What SMAPI is telling you".
    public var insightsTitle: String
    /// Buttons for an insight. Without them, an insight about a source gets "Show Messages".
    public var insightActions: ((LogInsight) -> AnyView)?
    /// A banner above everything, from the log ("This save uses mods you don't have").
    public var banner: ((LogDocument) -> AnyView)?
    /// More items for the header's first line, after the log's metadata.
    public var headerAccessory: (() -> AnyView)?
    /// The panel at the right, with its toolbar button title ("Loaded Mods").
    public var inspectorTitle: String?
    public var inspector: ((LogDocument) -> AnyView)?
    /// An inspector that follows the selection: the selected entries (none,
    /// one, or several) and the log. Used instead of `inspector` when set;
    /// double-clicking a row opens it.
    public var entryInspector: ((_ selected: [LogEntry], _ document: LogDocument) -> AnyView)?
    /// More items for the Share menu ("Upload to smapi.io…"). They get the shown text.
    public var shareActions: [ShareAction]
    /// The color of a source's name; the app's own sources stand out.
    public var sourceColor: (String) -> Color

    public struct ShareAction {
        public var title: String
        public var action: (_ text: String) -> Void
        public init(_ title: String, action: @escaping (_ text: String) -> Void) {
            self.title = title
            self.action = action
        }
    }

    /// Texts left nil get LogKit's own, in the person's language.
    public init(emptyTitle: String? = nil,
                emptyMessage: String? = nil,
                emptyActions: (() -> AnyView)? = nil,
                insightsTitle: String? = nil,
                insightActions: ((LogInsight) -> AnyView)? = nil,
                banner: ((LogDocument) -> AnyView)? = nil,
                headerAccessory: (() -> AnyView)? = nil,
                inspectorTitle: String? = nil,
                inspector: ((LogDocument) -> AnyView)? = nil,
                entryInspector: ((_ selected: [LogEntry], _ document: LogDocument) -> AnyView)? = nil,
                shareActions: [ShareAction] = [],
                sourceColor: @escaping (String) -> Color = { _ in .indigo }) {
        self.emptyTitle = emptyTitle ?? String(localized: "No Log Yet", bundle: .module)
        self.emptyMessage = emptyMessage ?? String(localized: "Messages appear here as they're logged.", bundle: .module)
        self.emptyActions = emptyActions
        self.insightsTitle = insightsTitle ?? String(localized: "What the log is telling you", bundle: .module)
        self.insightActions = insightActions
        self.banner = banner
        self.headerAccessory = headerAccessory
        self.inspectorTitle = inspectorTitle
        self.inspector = inspector
        self.entryInspector = entryInspector
        self.shareActions = shareActions
        self.sourceColor = sourceColor
    }
}
