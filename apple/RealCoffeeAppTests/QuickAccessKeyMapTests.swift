import AppKit
import Carbon
import SwiftUI
import Testing
@testable import RealCoffee

@Suite
struct QuickAccessKeyMapTests {
    private func action(
        _ keyCode: Int,
        _ characters: String? = nil,
        _ modifiers: NSEvent.ModifierFlags = [],
        unlocked: Bool = true,
        reprompt: Bool = false
    ) -> QuickAccessKeyAction? {
        QuickAccessKeyMap.action(
            keyCode: UInt16(keyCode),
            characters: characters,
            modifiers: modifiers,
            isUnlocked: unlocked,
            repromptPending: reprompt
        )
    }

    @Test
    func controlNAndPMatchDownAndUpArrows() {
        #expect(action(kVK_ANSI_N, "n", .control) == action(kVK_DownArrow))
        #expect(action(kVK_ANSI_N, "n", .control) == .moveSelectionDown)
        #expect(action(kVK_ANSI_P, "p", .control) == action(kVK_UpArrow))
        #expect(action(kVK_ANSI_P, "p", .control) == .moveSelectionUp)
    }

    @Test
    func otherControlKeysPassThrough() {
        #expect(action(kVK_ANSI_A, "a", .control) == nil)
        #expect(action(kVK_ANSI_E, "e", .control) == nil)
        #expect(action(kVK_ANSI_K, "k", .control) == nil)
        #expect(action(kVK_ANSI_N, "n", [.control, .shift]) == nil)
        #expect(action(kVK_ANSI_N, "n") == nil)
    }

    @Test
    func controlNAndPPassThroughWhileLockedOrReprompting() {
        #expect(action(kVK_ANSI_N, "n", .control, unlocked: false) == nil)
        #expect(action(kVK_ANSI_P, "p", .control, unlocked: false) == nil)
        #expect(action(kVK_ANSI_N, "n", .control, reprompt: true) == nil)
        #expect(action(kVK_ANSI_P, "p", .control, reprompt: true) == nil)
    }

    @Test
    func existingKeysKeepTheirActions() {
        #expect(action(kVK_Escape) == .dismiss)
        #expect(action(kVK_Escape, unlocked: false) == .dismiss)
        #expect(action(kVK_Return) == .performPrimaryAction)
        #expect(action(kVK_ANSI_KeypadEnter) == .performPrimaryAction)
        #expect(action(kVK_UpArrow) == .moveSelectionUp)
        #expect(action(kVK_DownArrow) == .moveSelectionDown)
        #expect(action(kVK_ANSI_O, "o", .command) == .window(.website))
        #expect(action(kVK_ANSI_O, "o", .command, unlocked: false) == nil)
        #expect(action(kVK_ANSI_1, "1", .command) == nil)
        #expect(action(kVK_ANSI_2, "2", .command) == nil)
        #expect(action(kVK_ANSI_3, "3", .command) == nil)
        #expect(action(kVK_ANSI_1, "1", .command, unlocked: false) == nil)
        #expect(action(kVK_Return, nil, .shift) == .window(.openInMainWindow))
        #expect(action(kVK_UpArrow, nil, .shift) == nil)
        #expect(action(kVK_Return, unlocked: false) == nil)
    }

    @Test
    func windowCommandsMatchTheMenuAndRespectPromptOwnership() {
        let bindings: [(Int, String, VaultWindowCommand)] = [
            (kVK_ANSI_O, "o", .website),
            (kVK_ANSI_E, "e", .edit),
            (kVK_ANSI_N, "n", .create),
            (kVK_ANSI_G, "g", .generator),
        ]
        for (code, letter, command) in bindings {
            #expect(action(code, letter, .command) == .window(command))
            #expect(action(code, letter.uppercased(), [.capsLock, .command]) == .window(command))
            #expect(action(code, letter, .command, unlocked: false) == nil)
            #expect(action(code, letter, .command, reprompt: true) == nil)
            #expect(action(code, letter, [.command, .shift]) == nil)
            #expect(action(code, letter, [.command, .option]) == nil)
            #expect(action(code, letter) == nil)
            #expect(command.keys == "⌘" + letter.uppercased())
            #expect(command.accessibleKeys == "Command-" + letter.uppercased())
            #expect(String(command.shortcut.key.character) == letter)
            #expect(command.shortcut.modifiers == .command)
        }
        for code in [kVK_Return, kVK_ANSI_KeypadEnter] {
            #expect(action(code, nil, .shift) == .window(.openInMainWindow))
            #expect(action(code, nil, .shift, unlocked: false) == .window(.openInMainWindow))
            #expect(action(code, nil, .shift, reprompt: true) == nil)
            #expect(action(code, nil, [.command, .shift]) == nil)
            #expect(action(code, nil, .command) == nil)
        }
        #expect(VaultWindowCommand.openInMainWindow.keys == "⇧↩")
        #expect(VaultWindowCommand.openInMainWindow.accessibleKeys == "Shift-Return")
        #expect(VaultWindowCommand.openInMainWindow.shortcut.key == .return)
        #expect(VaultWindowCommand.openInMainWindow.shortcut.modifiers == .shift)
    }

    @Test
    func onlyTheThreeContextualCopyChordsAreActive() {
        for shortcut in VaultCopyShortcut.allCases {
            let flags = shortcut.modifiers
            #expect(action(kVK_ANSI_C, "c", flags) == .copy(shortcut))
            #expect(action(kVK_ANSI_C, "C", flags) == .copy(shortcut))
            #expect(action(kVK_ANSI_C, "c", flags, unlocked: false) == nil)
            #expect(action(kVK_ANSI_C, "c", flags, reprompt: true) == nil)
            #expect(action(kVK_ANSI_C, "c", flags.union(.control)) == nil)
            #expect(action(kVK_ANSI_X, "x", flags) == nil)
        }
        #expect(action(kVK_ANSI_C, "c", .command) == .copy(.primary))
        #expect(action(kVK_ANSI_C, "C", [.command, .shift]) == .copy(.secondary))
        #expect(action(kVK_ANSI_C, "c", [.command, .option]) == .copy(.tertiary))
        #expect(action(kVK_ANSI_C, "c", [.command, .shift, .option]) == nil)
        #expect(action(kVK_ANSI_C, "c", []) == nil)
    }

    @Test
    func presentationShortcutsUseExactModifiersAndNeverClaimTheReservedLockChord() {
        let chords: [NSEvent.ModifierFlags] = [.command, [.command, .shift]]
        for key in ["p", "P"] {
            #expect(action(kVK_ANSI_P, key, .command) == .present(.reveal))
            #expect(action(kVK_ANSI_P, key, [.command, .shift]) == .present(.largeType))
            #expect(action(kVK_ANSI_P, key, [.command, .option]) == nil)
            #expect(action(kVK_ANSI_P, key, [.command, .control, .shift]) == nil)
            for flags in chords {
                #expect(action(kVK_ANSI_P, key, flags, unlocked: false) == nil)
                #expect(action(kVK_ANSI_P, key, flags, reprompt: true) == nil)
            }
        }
        #expect(action(kVK_ANSI_L, "l", .command) == .lock)
        #expect(action(kVK_ANSI_L, "l", .command, reprompt: true) == .lock)
        #expect(action(kVK_ANSI_L, "l", .command, unlocked: false) == nil)
        #expect(action(kVK_ANSI_L, "l", [.command, .option]) == nil)
        #expect(action(kVK_ANSI_L, "l", [.command, .option], reprompt: true) == nil)
    }

    @Test
    func repromptOnlyAcceptsPlainReturnEscapeAndLock() {
        #expect(action(kVK_Return, reprompt: true) == .submitReprompt)
        #expect(action(kVK_ANSI_KeypadEnter, reprompt: true) == .submitReprompt)
        #expect(action(kVK_Return, nil, .shift, reprompt: true) == nil)
        #expect(action(kVK_UpArrow, reprompt: true) == nil)
        #expect(action(kVK_ANSI_O, "o", .command, reprompt: true) == nil)
        #expect(action(kVK_Escape, reprompt: true) == .dismiss)
        #expect(action(kVK_Return, unlocked: false, reprompt: true) == nil)
    }
}
