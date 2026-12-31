import SwiftUI

struct KeyboardShortcutsView: View {
    let quickAccessShortcut: String

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 6) {
                    heading("Quick Access")
                    entry("Toggle Quick Access", quickAccessShortcut)
                    entry("Search", "Type")
                    entry("Previous result", "↑ or ⌃P")
                    entry("Next result", "↓ or ⌃N")
                    entry("Copy the primary field and close", "↩")
                    entry(VaultWindowCommand.openInMainWindow.title, VaultWindowCommand.openInMainWindow.keys)
                    entry("Dismiss or cancel the prompt", "Esc")
                }
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    heading("Main Window and Quick Access")
                    entry("Open Website or API Endpoint", VaultWindowCommand.website.keys)
                    entry(VaultWindowCommand.edit.title, VaultWindowCommand.edit.keys)
                    entry(VaultWindowCommand.create.title, VaultWindowCommand.create.keys)
                    entry(VaultWindowCommand.generator.title, VaultWindowCommand.generator.keys)
                    entry("Reveal or hide the primary secret", VaultPresentationAction.reveal.keys)
                    entry("Toggle Large Type", VaultPresentationAction.largeType.keys)
                    entry("Copy the primary field", VaultCopyShortcut.primary.keys)
                    entry("Copy the secondary field", VaultCopyShortcut.secondary.keys)
                    entry("Copy TOTP or card security code", VaultCopyShortcut.tertiary.keys)
                    entry("Lock Vault", "⌘L")
                }
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    heading("Main Window")
                    entry("Duplicate", "⌘D")
                    entry("Find in Vault", "⌘F")
                    ForEach(VaultHistoryDirection.allCases, id: \.self) { direction in
                        entry(direction.title, direction.keys)
                    }
                    entry("New Folder", "⇧⌘N")
                    entry("Rename a focused folder", "↩")
                    entry("Sync Now", "⌘R")
                    entry("Move to Trash", "⌘⌫")
                    entry("Save edits", "⌘S")
                    entry("Cancel editing", "Esc")
                }
            }
            .padding(22)
        }
        .frame(minWidth: 380, minHeight: 320)
    }

    private func heading(_ title: String) -> some View {
        Text(title)
            .font(.headline)
            .accessibilityAddTraits(.isHeader)
    }

    private func entry(_ title: String, _ keys: String) -> some View {
        LabeledContent(title) {
            Text(keys).fontWeight(.medium)
        }
        .accessibilityElement(children: .combine)
    }
}
