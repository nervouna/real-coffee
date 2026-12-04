import AppKit
import Carbon
import Foundation
import Observation

struct GlobalHotkeyConfiguration: Codable, Equatable, Hashable, Sendable {
    let keyCode: UInt32
    let carbonModifiers: UInt32

    static let `default` = GlobalHotkeyConfiguration(
        keyCode: UInt32(kVK_Space),
        carbonModifiers: UInt32(optionKey)
    )

    static let supportedCarbonModifiersMask: UInt32 = UInt32(cmdKey | optionKey | controlKey | shiftKey)
    static let requiredPrimaryModifiersMask: UInt32 = UInt32(cmdKey | optionKey | controlKey)

    init(keyCode: UInt32, carbonModifiers: UInt32) {
        self.keyCode = keyCode
        self.carbonModifiers = carbonModifiers & Self.supportedCarbonModifiersMask
    }

    init?(keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags) {
        let carbonMods = Self.carbonModifiers(from: modifierFlags)
        let candidate = GlobalHotkeyConfiguration(keyCode: UInt32(keyCode), carbonModifiers: carbonMods)
        guard candidate.isValid else {
            return nil
        }
        self = candidate
    }

    var isValid: Bool {
        (carbonModifiers & Self.requiredPrimaryModifiersMask) != 0
    }

    var modifierSymbols: String {
        var result = ""
        if (carbonModifiers & UInt32(controlKey)) != 0 {
            result += "⌃"
        }
        if (carbonModifiers & UInt32(optionKey)) != 0 {
            result += "⌥"
        }
        if (carbonModifiers & UInt32(shiftKey)) != 0 {
            result += "⇧"
        }
        if (carbonModifiers & UInt32(cmdKey)) != 0 {
            result += "⌘"
        }
        return result
    }

    var keyDisplayName: String {
        Self.displayName(forKeyCode: keyCode)
    }

    var displayString: String {
        "\(modifierSymbols)\(keyDisplayName)"
    }

    static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var result: UInt32 = 0
        if flags.contains(.command) {
            result |= UInt32(cmdKey)
        }
        if flags.contains(.option) {
            result |= UInt32(optionKey)
        }
        if flags.contains(.control) {
            result |= UInt32(controlKey)
        }
        if flags.contains(.shift) {
            result |= UInt32(shiftKey)
        }
        return result
    }

    static func cocoaModifiers(from carbonModifiers: UInt32) -> NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if (carbonModifiers & UInt32(cmdKey)) != 0 {
            flags.insert(.command)
        }
        if (carbonModifiers & UInt32(optionKey)) != 0 {
            flags.insert(.option)
        }
        if (carbonModifiers & UInt32(controlKey)) != 0 {
            flags.insert(.control)
        }
        if (carbonModifiers & UInt32(shiftKey)) != 0 {
            flags.insert(.shift)
        }
        return flags
    }

    static func displayName(forKeyCode keyCode: UInt32) -> String {
        if let mapped = keyCodeNames[keyCode] {
            return mapped
        }
        return "Key(\(keyCode))"
    }

    private static let keyCodeNames: [UInt32: String] = [
        UInt32(kVK_Space): "Space",
        UInt32(kVK_Return): "Return",
        UInt32(kVK_Tab): "Tab",
        UInt32(kVK_Delete): "Delete",
        UInt32(kVK_ForwardDelete): "FwdDel",
        UInt32(kVK_Escape): "Esc",
        UInt32(kVK_UpArrow): "↑",
        UInt32(kVK_DownArrow): "↓",
        UInt32(kVK_LeftArrow): "←",
        UInt32(kVK_RightArrow): "→",
        UInt32(kVK_ANSI_A): "A",
        UInt32(kVK_ANSI_B): "B",
        UInt32(kVK_ANSI_C): "C",
        UInt32(kVK_ANSI_D): "D",
        UInt32(kVK_ANSI_E): "E",
        UInt32(kVK_ANSI_F): "F",
        UInt32(kVK_ANSI_G): "G",
        UInt32(kVK_ANSI_H): "H",
        UInt32(kVK_ANSI_I): "I",
        UInt32(kVK_ANSI_J): "J",
        UInt32(kVK_ANSI_K): "K",
        UInt32(kVK_ANSI_L): "L",
        UInt32(kVK_ANSI_M): "M",
        UInt32(kVK_ANSI_N): "N",
        UInt32(kVK_ANSI_O): "O",
        UInt32(kVK_ANSI_P): "P",
        UInt32(kVK_ANSI_Q): "Q",
        UInt32(kVK_ANSI_R): "R",
        UInt32(kVK_ANSI_S): "S",
        UInt32(kVK_ANSI_T): "T",
        UInt32(kVK_ANSI_U): "U",
        UInt32(kVK_ANSI_V): "V",
        UInt32(kVK_ANSI_W): "W",
        UInt32(kVK_ANSI_X): "X",
        UInt32(kVK_ANSI_Y): "Y",
        UInt32(kVK_ANSI_Z): "Z",
        UInt32(kVK_ANSI_0): "0",
        UInt32(kVK_ANSI_1): "1",
        UInt32(kVK_ANSI_2): "2",
        UInt32(kVK_ANSI_3): "3",
        UInt32(kVK_ANSI_4): "4",
        UInt32(kVK_ANSI_5): "5",
        UInt32(kVK_ANSI_6): "6",
        UInt32(kVK_ANSI_7): "7",
        UInt32(kVK_ANSI_8): "8",
        UInt32(kVK_ANSI_9): "9",
        UInt32(kVK_ANSI_Minus): "-",
        UInt32(kVK_ANSI_Equal): "=",
        UInt32(kVK_ANSI_LeftBracket): "[",
        UInt32(kVK_ANSI_RightBracket): "]",
        UInt32(kVK_ANSI_Backslash): "\\",
        UInt32(kVK_ANSI_Semicolon): ";",
        UInt32(kVK_ANSI_Quote): "'",
        UInt32(kVK_ANSI_Comma): ",",
        UInt32(kVK_ANSI_Period): ".",
        UInt32(kVK_ANSI_Slash): "/",
        UInt32(kVK_ANSI_Grave): "`",
        UInt32(kVK_F1): "F1",
        UInt32(kVK_F2): "F2",
        UInt32(kVK_F3): "F3",
        UInt32(kVK_F4): "F4",
        UInt32(kVK_F5): "F5",
        UInt32(kVK_F6): "F6",
        UInt32(kVK_F7): "F7",
        UInt32(kVK_F8): "F8",
        UInt32(kVK_F9): "F9",
        UInt32(kVK_F10): "F10",
        UInt32(kVK_F11): "F11",
        UInt32(kVK_F12): "F12",
    ]
}

enum GlobalHotkeyError: Error, Equatable, Sendable {
    case invalidConfiguration
    case handlerInstallFailed(status: OSStatus)
    case registrationFailed(status: OSStatus)
}

@MainActor
protocol GlobalHotkeyToken: AnyObject {
    func invalidate()
}

@MainActor
protocol GlobalHotkeyRegistering: AnyObject {
    func register(
        configuration: GlobalHotkeyConfiguration,
        handler: @escaping @MainActor () -> Void
    ) throws -> any GlobalHotkeyToken
}

@MainActor
private final class CarbonHotkeyRegistry {
    static let shared = CarbonHotkeyRegistry()
    static let signature: OSType = 0x5243484B

    private var eventHandlerRef: EventHandlerRef?
    private var nextId: UInt32 = 1
    private var handlers: [UInt32: @MainActor () -> Void] = [:]

    func ensureHandlerInstalled() throws {
        guard eventHandlerRef == nil else {
            return
        }
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        var installedRef: EventHandlerRef?
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, eventRef, _ -> OSStatus in
                guard let eventRef else {
                    return noErr
                }
                var hotKeyID = EventHotKeyID()
                let paramStatus = GetEventParameter(
                    eventRef,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard paramStatus == noErr, hotKeyID.signature == CarbonHotkeyRegistry.signature else {
                    return noErr
                }
                let identifier = hotKeyID.id
                Task { @MainActor in
                    CarbonHotkeyRegistry.shared.dispatch(id: identifier)
                }
                return noErr
            },
            1,
            &eventType,
            nil,
            &installedRef
        )
        guard status == noErr else {
            throw GlobalHotkeyError.handlerInstallFailed(status: status)
        }
        eventHandlerRef = installedRef
    }

    func allocateId(handler: @escaping @MainActor () -> Void) -> UInt32 {
        let id = nextId
        nextId &+= 1
        if nextId == 0 {
            nextId = 1
        }
        handlers[id] = handler
        return id
    }

    func removeHandler(id: UInt32) {
        handlers.removeValue(forKey: id)
    }

    func dispatch(id: UInt32) {
        handlers[id]?()
    }
}

@MainActor
private final class CarbonHotkeyToken: GlobalHotkeyToken {
    private let id: UInt32
    private var hotKeyRef: EventHotKeyRef?
    private var invalidated = false

    init(id: UInt32, hotKeyRef: EventHotKeyRef) {
        self.id = id
        self.hotKeyRef = hotKeyRef
    }

    func invalidate() {
        guard !invalidated else {
            return
        }
        invalidated = true
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        CarbonHotkeyRegistry.shared.removeHandler(id: id)
    }
}

@MainActor
final class CarbonGlobalHotkeyRegistrar: GlobalHotkeyRegistering {
    func register(
        configuration: GlobalHotkeyConfiguration,
        handler: @escaping @MainActor () -> Void
    ) throws -> any GlobalHotkeyToken {
        guard configuration.isValid else {
            throw GlobalHotkeyError.invalidConfiguration
        }
        try CarbonHotkeyRegistry.shared.ensureHandlerInstalled()
        let id = CarbonHotkeyRegistry.shared.allocateId(handler: handler)
        let hotKeyID = EventHotKeyID(signature: CarbonHotkeyRegistry.signature, id: id)
        var hotKeyRef: EventHotKeyRef?
        let status = RegisterEventHotKey(
            configuration.keyCode,
            configuration.carbonModifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        guard status == noErr, let hotKeyRef else {
            CarbonHotkeyRegistry.shared.removeHandler(id: id)
            throw GlobalHotkeyError.registrationFailed(status: status)
        }
        return CarbonHotkeyToken(id: id, hotKeyRef: hotKeyRef)
    }
}

@MainActor
@Observable
final class GlobalHotkeyManager {
    static let defaultsKey = "realcoffee.quickAccessHotkey"

    private(set) var configuration: GlobalHotkeyConfiguration
    private(set) var isRegistered: Bool = false
    private(set) var registrationError: String?

    private let userDefaults: UserDefaults
    private let registrar: any GlobalHotkeyRegistering
    private var activeToken: (any GlobalHotkeyToken)?
    private var onTrigger: (@MainActor () -> Void)?

    init(
        userDefaults: UserDefaults = .standard,
        registrar: any GlobalHotkeyRegistering = CarbonGlobalHotkeyRegistrar()
    ) {
        self.userDefaults = userDefaults
        self.registrar = registrar
        self.configuration = Self.loadConfiguration(from: userDefaults)
    }

    func start(onTrigger: @escaping @MainActor () -> Void) {
        self.onTrigger = onTrigger
        registerCurrentConfiguration()
    }

    func stop() {
        activeToken?.invalidate()
        activeToken = nil
        isRegistered = false
        onTrigger = nil
    }

    @discardableResult
    func updateConfiguration(_ newConfiguration: GlobalHotkeyConfiguration) -> Bool {
        guard newConfiguration.isValid else {
            registrationError = "Shortcut must include Command, Option, or Control."
            return false
        }
        configuration = newConfiguration
        persistConfiguration(newConfiguration)
        registrationError = nil
        if onTrigger != nil {
            return registerCurrentConfiguration()
        }
        return true
    }

    @discardableResult
    func resetToDefault() -> Bool {
        updateConfiguration(.default)
    }

    @discardableResult
    private func registerCurrentConfiguration() -> Bool {
        activeToken?.invalidate()
        activeToken = nil
        isRegistered = false

        guard let onTrigger else {
            return false
        }

        do {
            activeToken = try registrar.register(configuration: configuration, handler: onTrigger)
            isRegistered = true
            registrationError = nil
            return true
        } catch let error as GlobalHotkeyError {
            registrationError = Self.describeError(error)
            return false
        } catch {
            registrationError = error.localizedDescription
            return false
        }
    }

    private func persistConfiguration(_ configuration: GlobalHotkeyConfiguration) {
        if let data = try? JSONEncoder().encode(configuration) {
            userDefaults.set(data, forKey: Self.defaultsKey)
        }
    }

    private static func loadConfiguration(from userDefaults: UserDefaults) -> GlobalHotkeyConfiguration {
        guard let data = userDefaults.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(GlobalHotkeyConfiguration.self, from: data),
              decoded.isValid
        else {
            return .default
        }
        return decoded
    }

    private static func describeError(_ error: GlobalHotkeyError) -> String {
        switch error {
        case .invalidConfiguration:
            return "Shortcut must include Command, Option, or Control."
        case .handlerInstallFailed(let status):
            return "Could not install Carbon hotkey handler (status \(status))."
        case .registrationFailed(let status):
            return "Could not register global shortcut (status \(status)); it may already be in use."
        }
    }
}
