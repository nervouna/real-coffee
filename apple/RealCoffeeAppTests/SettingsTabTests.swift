import AppKit
import Foundation
import Testing
@testable import RealCoffee

@Suite
struct SettingsTabTests {
    private func isolatedDefaults() -> (UserDefaults, String) {
        let suite = "SettingsTabTests.\(UUID().uuidString)"
        return (UserDefaults(suiteName: suite)!, suite)
    }

    @Test
    func tabsAreInTheSpecifiedOrder() {
        #expect(SettingsTab.allCases == [.general, .security, .quickAccess, .browserBridge, .account])
    }

    @Test
    func everyTabHasATitleAndAResolvableSymbol() {
        for tab in SettingsTab.allCases {
            #expect(!tab.title.isEmpty)
            #expect(NSImage(systemSymbolName: tab.symbolName, accessibilityDescription: nil) != nil)
        }
    }

    @Test
    func freshDefaultsSelectGeneral() {
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(SettingsTab.selected(in: defaults) == .general)
    }

    @Test
    func storedTabIsReadBack() {
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        for tab in SettingsTab.allCases {
            SettingsTab.select(tab, in: defaults)
            #expect(SettingsTab.selected(in: defaults) == tab)
        }
    }

    @Test
    func unknownStoredValueSelectsGeneral() {
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("nonsense", forKey: SettingsTab.selectedKey)
        #expect(SettingsTab.selected(in: defaults) == .general)
        defaults.set(3, forKey: SettingsTab.selectedKey)
        #expect(SettingsTab.selected(in: defaults) == .general)
    }
}
