import Foundation

/// Raw values for both historical designs are part of the saved preference contract.
enum AppDesign: String, CaseIterable, Identifiable {
    case refreshed
    case modern
    case legacy

    static let storageKey = "settings.appDesign"
    static let primaryChoices: [AppDesign] = [.refreshed, .modern]
    static let fallback: AppDesign = .modern

    var id: String { rawValue }

    static func stored(in defaults: UserDefaults = .standard) -> AppDesign {
        defaults.string(forKey: storageKey).flatMap(Self.init(rawValue:)) ?? fallback
    }
}
