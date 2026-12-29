import AppKit
import Carbon
import Foundation
import Testing
@testable import RealCoffee

@MainActor
private final class MockHotkeyToken: GlobalHotkeyToken {
    private(set) var invalidateCallCount = 0
    let onInvalidate: () -> Void

    init(onInvalidate: @escaping () -> Void) {
        self.onInvalidate = onInvalidate
    }

    func invalidate() {
        invalidateCallCount += 1
        onInvalidate()
    }
}

@MainActor
private final class MockGlobalHotkeyRegistrar: GlobalHotkeyRegistering {
    var registeredConfigurations: [GlobalHotkeyConfiguration] = []
    var activeHandlers: [(@MainActor () -> Void)] = []
    var tokens: [MockHotkeyToken] = []
    var shouldThrowError: Error?

    func register(
        configuration: GlobalHotkeyConfiguration,
        handler: @escaping @MainActor () -> Void
    ) throws -> any GlobalHotkeyToken {
        if let shouldThrowError {
            throw shouldThrowError
        }
        registeredConfigurations.append(configuration)
        activeHandlers.append(handler)
        let index = activeHandlers.count - 1
        let token = MockHotkeyToken { [weak self] in
            if let self, index < self.activeHandlers.count {
                self.activeHandlers[index] = {}
            }
        }
        tokens.append(token)
        return token
    }

    func triggerLatest() {
        activeHandlers.last?()
    }
}

@Suite
struct QuickAccessHotkeyTests {
    @Test
    func defaultConfigurationIsOptionSpace() {
        let config = GlobalHotkeyConfiguration.default
        #expect(config.keyCode == UInt32(kVK_Space))
        #expect(config.carbonModifiers == UInt32(optionKey))
        #expect(config.isValid)
        #expect(config.displayString == "⌥Space")
    }

    @Test
    func carbonModifierAndKeyCodeMappingCoversCommonShortcuts() {
        let flags: NSEvent.ModifierFlags = [.command, .shift, .capsLock]
        let carbon = GlobalHotkeyConfiguration.carbonModifiers(from: flags)
        #expect(carbon == UInt32(cmdKey | shiftKey))

        let roundTrip = GlobalHotkeyConfiguration.cocoaModifiers(from: carbon)
        #expect(roundTrip.contains(.command))
        #expect(roundTrip.contains(.shift))
        #expect(!roundTrip.contains(.option))

        let kConfig = GlobalHotkeyConfiguration(
            keyCode: UInt16(kVK_ANSI_K),
            modifierFlags: [.command, .shift]
        )
        #expect(kConfig != nil)
        #expect(kConfig?.displayString == "⇧⌘K")

        let invalidNoModifier = GlobalHotkeyConfiguration(
            keyCode: UInt16(kVK_ANSI_K),
            modifierFlags: []
        )
        #expect(invalidNoModifier == nil)

        let invalidShiftOnly = GlobalHotkeyConfiguration(
            keyCode: UInt16(kVK_ANSI_K),
            modifierFlags: [.shift]
        )
        #expect(invalidShiftOnly == nil)
    }

    @Test
    func configurationCodableRoundTrip() throws {
        let original = GlobalHotkeyConfiguration(
            keyCode: UInt32(kVK_ANSI_P),
            carbonModifiers: UInt32(cmdKey | optionKey)
        )
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(GlobalHotkeyConfiguration.self, from: data)
        #expect(decoded == original)
        #expect(decoded.displayString == "⌥⌘P")
    }

    @Test
    @MainActor
    func managerPersistsCustomHotkeyAndReregistersCleanly() throws {
        let suiteName = "io.damao.realcoffee.hotkeytest.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let registrar = MockGlobalHotkeyRegistrar()
        let manager = GlobalHotkeyManager(userDefaults: defaults, registrar: registrar)
        #expect(manager.configuration == .default)

        var triggerCount = 0
        manager.start {
            triggerCount += 1
        }
        #expect(manager.isRegistered)
        #expect(registrar.registeredConfigurations == [.default])

        registrar.triggerLatest()
        #expect(triggerCount == 1)

        let custom = GlobalHotkeyConfiguration(
            keyCode: UInt32(kVK_ANSI_K),
            carbonModifiers: UInt32(cmdKey | shiftKey)
        )
        let updated = manager.updateConfiguration(custom)
        #expect(updated)
        #expect(manager.configuration == custom)
        #expect(manager.isRegistered)
        #expect(manager.registrationError == nil)
        #expect(registrar.tokens.first?.invalidateCallCount == 1)
        #expect(registrar.registeredConfigurations.last == custom)
        registrar.activeHandlers[0]()
        #expect(triggerCount == 1)
        registrar.triggerLatest()
        #expect(triggerCount == 2)
        #expect(manager.configuration.displayString == "⇧⌘K")

        let reloadedManager = GlobalHotkeyManager(userDefaults: defaults, registrar: MockGlobalHotkeyRegistrar())
        #expect(reloadedManager.configuration == custom)

        manager.resetToDefault()
        #expect(manager.configuration == .default)
        #expect(registrar.registeredConfigurations.last == .default)
        registrar.activeHandlers[1]()
        #expect(triggerCount == 2)
        registrar.triggerLatest()
        #expect(triggerCount == 3)
        #expect(manager.configuration.displayString == "⌥Space")

        manager.stop()
        #expect(!manager.isRegistered)
        #expect(registrar.tokens.last?.invalidateCallCount == 1)
    }

    @Test
    @MainActor
    func managerReportsRegistrationFailureAndRejectsInvalidHotkey() throws {
        let suiteName = "io.damao.realcoffee.hotkeyfail.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let registrar = MockGlobalHotkeyRegistrar()
        registrar.shouldThrowError = GlobalHotkeyError.registrationFailed(status: -9878)

        let manager = GlobalHotkeyManager(userDefaults: defaults, registrar: registrar)
        manager.start {}
        #expect(!manager.isRegistered)
        #expect(manager.registrationError != nil)

        let invalid = GlobalHotkeyConfiguration(keyCode: UInt32(kVK_ANSI_A), carbonModifiers: 0)
        #expect(!manager.updateConfiguration(invalid))
        #expect(manager.configuration == .default)
    }

    @Test
    @MainActor
    func panelFrameCentersOnScreenContainingMouseCursor() {
        let leftFrame = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let rightFrame = NSRect(x: 1440, y: 0, width: 1920, height: 1080)
        let panelSize = CGSize(width: 620, height: 420)

        let centeredRight = QuickAccessPanelController.centeredFrame(
            panelSize: panelSize,
            mouseLocation: NSPoint(x: 2000, y: 500),
            visibleFrames: [leftFrame, rightFrame],
            screenFrames: [leftFrame, rightFrame],
            fallbackVisibleFrame: leftFrame
        )
        #expect(centeredRight == NSRect(x: 2090, y: 330, width: 620, height: 420))

        let centeredLeft = QuickAccessPanelController.centeredFrame(
            panelSize: panelSize,
            mouseLocation: NSPoint(x: 200, y: 200),
            visibleFrames: [leftFrame, rightFrame],
            screenFrames: [leftFrame, rightFrame],
            fallbackVisibleFrame: rightFrame
        )
        #expect(centeredLeft == NSRect(x: 410, y: 240, width: 620, height: 420))
    }
}
