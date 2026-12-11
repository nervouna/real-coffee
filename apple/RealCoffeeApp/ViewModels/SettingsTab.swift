import Foundation

enum SettingsTab: String, CaseIterable, Identifiable {
    case general
    case security
    case quickAccess
    case browserBridge
    case account

    static let selectedKey = "settingsSelectedTab"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "General"
        case .security: return "Security"
        case .quickAccess: return "Quick Access"
        case .browserBridge: return "Browser Bridge"
        case .account: return "Account"
        }
    }

    var symbolName: String {
        switch self {
        case .general: return "gearshape"
        case .security: return "lock.shield"
        case .quickAccess: return "command"
        case .browserBridge: return "puzzlepiece.extension"
        case .account: return "person.crop.circle"
        }
    }

    static func selected(in userDefaults: UserDefaults) -> SettingsTab {
        userDefaults.string(forKey: selectedKey).flatMap(SettingsTab.init(rawValue:)) ?? .general
    }

    static func select(_ tab: SettingsTab, in userDefaults: UserDefaults) {
        userDefaults.set(tab.rawValue, forKey: selectedKey)
    }
}
