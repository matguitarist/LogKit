import SwiftUI

extension LogLevel {
    /// Console colors: dim trace and debug, plain info, orange warnings, red errors, purple alerts.
    public var color: Color {
        switch self {
        case .trace: .gray
        case .debug: .secondary
        case .info: .primary
        case .warning: .orange
        case .error: .red
        case .critical: .purple
        }
    }

    public var symbol: String {
        switch self {
        case .trace: "ellipsis.circle"
        case .debug: "ladybug"
        case .info: "info.circle"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "xmark.octagon.fill"
        case .critical: "bell.fill"
        }
    }

    public var title: String {
        switch self {
        case .trace: String(localized: "Trace", bundle: .module)
        case .debug: String(localized: "Debug", bundle: .module)
        case .info: String(localized: "Info", bundle: .module)
        case .warning: String(localized: "Warning", bundle: .module)
        case .error: String(localized: "Error", bundle: .module)
        case .critical: String(localized: "Alert", bundle: .module)
        }
    }
}

extension Bundle {
    static var logKitUIResources: Bundle { .module }
}
