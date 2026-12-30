import AppKit
import Carbon

enum QuickAccessKeyAction: Equatable {
    case dismiss
    case submitReprompt
    case window(VaultWindowCommand)
    case copy(VaultCopyShortcut)
    case present(VaultPresentationAction)
    case lock
    case moveSelectionUp
    case moveSelectionDown
    case performPrimaryAction
}

enum QuickAccessKeyMap {
    static func action(
        keyCode: UInt16,
        characters: String?,
        modifiers: NSEvent.ModifierFlags,
        isUnlocked: Bool,
        repromptPending: Bool
    ) -> QuickAccessKeyAction? {
        let mods = modifiers.intersection([.command, .option, .control, .shift])
        let isReturn = keyCode == UInt16(kVK_Return) || keyCode == UInt16(kVK_ANSI_KeypadEnter)

        if keyCode == UInt16(kVK_Escape) && mods.isEmpty {
            return .dismiss
        }

        let key = characters?.lowercased()
        if isUnlocked, mods == [.command], key == "l" {
            return .lock
        }
        if repromptPending && isUnlocked {
            return isReturn && mods.isEmpty ? .submitReprompt : nil
        }

        if isUnlocked, let action = VaultPresentationAction.matching(key, modifiers: mods) {
            return .present(action)
        }
        if isReturn, mods == .shift {
            return .window(.openInMainWindow)
        }
        if isUnlocked, mods == .command, let key, let command = VaultWindowCommand(rawValue: key),
           command != .openInMainWindow {
            return .window(command)
        }
        if isUnlocked, key == "c", let shortcut = VaultCopyShortcut.allCases.first(where: { $0.modifiers == mods }) {
            return .copy(shortcut)
        }

        if isUnlocked && mods == [.control] {
            switch key {
            case "p": return .moveSelectionUp
            case "n": return .moveSelectionDown
            default: break
            }
        }

        if isUnlocked && mods.isEmpty {
            switch keyCode {
            case UInt16(kVK_UpArrow): return .moveSelectionUp
            case UInt16(kVK_DownArrow): return .moveSelectionDown
            case UInt16(kVK_Return), UInt16(kVK_ANSI_KeypadEnter): return .performPrimaryAction
            default: break
            }
        }

        return nil
    }
}
