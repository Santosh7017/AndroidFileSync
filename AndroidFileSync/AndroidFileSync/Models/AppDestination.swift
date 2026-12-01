import Foundation

/// Top-level workspace destinations available in the sidebar, independent of ADB device state.
enum AppDestination: String, CaseIterable, Hashable, Identifiable {
    case files
    case apps
    case quickShare

    var id: String { rawValue }
}
