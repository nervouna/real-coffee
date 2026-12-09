import AppKit
import Carbon

enum QuickAccessKeyAction: Equatable {
    case dismiss
    case submitReprompt
    case openInMainWindow
    case copyUsernameOrLabel
    case copyPrimarySecret
    case copyTotp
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

        if repromptPending && isUnlocked {
            return isReturn && mods.isEmpty ? .submitReprompt : nil
        }

        let key = characters?.lowercased()

        if mods == [.command] {
            if key == "o" {
                return .openInMainWindow
            }
            if isUnlocked {
                switch key {
                case "1": return .copyUsernameOrLabel
                case "2": return .copyPrimarySecret
                case "3": return .copyTotp
                default: break
                }
            }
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
