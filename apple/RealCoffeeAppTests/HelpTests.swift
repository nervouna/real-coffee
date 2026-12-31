import AppKit
import RealCoffeeKit
import SwiftUI
import Testing
@testable import RealCoffee

@MainActor
@Suite(.serialized)
struct HelpTests {
    private struct HostedHelp: View {
        @State private var topic = HelpTopic.overview
        let openWindow: @MainActor (String) -> Void

        var body: some View {
            HStack {
                VStack {
                    HelpMenu(topic: $topic, openWindow: openWindow)
                }
                .frame(width: 240)
                HelpView(topic: $topic)
                    .frame(width: 480, height: 400)
            }
            .environment(\.openURL, OpenURLAction { _ in
                Issue.record("Local help should not open a URL")
                return .discarded
            })
        }
    }

    private func hostHelp(openWindow: @escaping @MainActor (String) -> Void) -> (NSWindow, NSView) {
        HostedView.mount(
            HostedHelp(openWindow: openWindow), size: CGSize(width: 760, height: 440), style: .titled
        )
    }

    private struct Marker {
        let text: String
        let location: SourceLocation

        init(_ text: String, location: SourceLocation = #_sourceLocation) {
            self.text = text
            self.location = location
        }
    }

    @Test
    func menuSelectsEachGuideInTheSameHostedWindowAndKeepsShortcutsSeparate() async throws {
        var opened: [String] = []
        let (window, host) = hostHelp { opened.append($0) }
        defer { window.close() }
        try await waitForText([
            Marker("Help topic"),
            Marker("What would you like to do?"),
        ], in: host)
        let chrome = [
            Marker("Google Chrome only"),
            Marker("Settings"),
            Marker(SettingsTab.browserBridge.title),
            Marker("Install Host Manifest"),
            Marker("Installed browsers"),
            Marker("Extension folder"),
            Marker("Reveal in Finder"),
            Marker("chrome://extensions"),
            Marker("Developer mode"),
            Marker("Load unpacked"),
            Marker("ChromeExtension"),
            Marker("Transport"),
            Marker("Desktop Bridge only"),
        ]
        let autoFill = [
            Marker("System Settings"),
            Marker("AutoFill & Passwords"),
            Marker("search System Settings"),
            Marker("AutoFill Passwords and Passkeys"),
            Marker("Real Coffee AutoFill"),
        ]
        let gettingStarted = [
            Marker("three fields"),
            Marker("existing"),
            Marker("Server URL"),
            Marker("Email"),
            Marker("Sign In"),
            Marker("Two-Factor Verification"),
            Marker("Find in Vault"),
            Marker("View > Show Details"),
            Marker("Lock Vault"),
        ]
        let credits = [
            Marker("Sparkle"),
            Marker("UniFFI"),
        ]
        let guides: [(String, [Marker])] = [
            ("Getting Started", gettingStarted),
            ("Google Chrome Guide", chrome),
            ("AutoFill Guide", autoFill),
            ("Google Chrome Guide", chrome),
            ("AutoFill Guide", autoFill),
            ("Acknowledgements", credits),
            ("Real Coffee Help", [Marker("What would you like to do?")]),
            ("Real Coffee Help", [Marker("What would you like to do?")]),
        ]
        #expect(NativeMessagingBrowser.supported == [.chrome])
        for (index, guide) in guides.enumerated() {
            let (title, markers) = guide
            try press(title, in: host)
            try await waitForText(markers, in: host) { opened.count == index + 1 }
            #expect(opened.last == "help")
        }
        #expect(opened.count == guides.count)
        try press("Keyboard Shortcuts", in: host)
        try await waitForText([Marker("What would you like to do?")], in: host) { opened.count == guides.count + 1 }
        #expect(opened.last == "keyboard-shortcuts")
        try press("Sign in and find an item", in: host)
        try await waitForText(gettingStarted, in: host)
        #expect(opened.count == guides.count + 1)
    }

    @Test
    func helpRemainsAvailableAcrossFocusLossAndLockWithoutDispatchingVaultCommands() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        let store = harness.store
        _ = try await store.signIn(
            baseUrl: "https://vault.invalid", email: "fixture@example.invalid",
            masterPassword: harness.engine.expectedMasterPassword
        )
        let suite = "HelpTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = VaultSplitViewModel(userDefaults: defaults)
        var focusedWindow = "main"
        let menu = VaultMenuContext(store: store, model: model, state: VaultMenuState()) { focusedWindow == "main" }
        try #require(menu.isAvailable)
        let (window, host) = hostHelp { focusedWindow = $0 }
        defer { window.close() }
        try await waitForText([Marker("What would you like to do?")], in: host)
        let copies = harness.pasteboard.changeCount
        try press("Getting Started", in: host)
        try await waitForText([Marker("Server URL")], in: host)
        #expect(focusedWindow == "help")
        #expect(!menu.isAvailable)
        menu.create()
        menu.find()
        menu.clearClipboard()
        #expect(model.presentedEditorMode == nil)
        #expect(model.searchFocusRequestToken == 0)
        #expect(harness.pasteboard.changeCount == copies)
        try await store.lock()
        try press("Google Chrome Guide", in: host)
        try await waitForText([Marker("Install Host Manifest")], in: host)
        #expect(store.status == .locked)
        #expect(!menu.isAvailable)
    }

    @Test
    func projectLinksKeepOnlyThePublicRepositoryAndIssueLabels() {
        #expect(HelpMenu.links.map(\.title) == [
            "Real Coffee on GitHub", "Release Notes", "Report an Issue", "Request a Feature",
        ])
        let repository = "https://github.com/nervouna/real-coffee"
        #expect(HelpMenu.links.map(\.url.absoluteString) == [
            repository, repository + "/releases", repository + "/issues/new?labels=bug",
            repository + "/issues/new?labels=enhancement",
        ])
    }

    private func press(_ title: String, in host: NSView, location: SourceLocation = #_sourceLocation) throws {
        let buttons = HostedView.elements(in: host).compactMap { $0 as? NSButton }
        let match = buttons.first {
            $0.accessibilityRole() == .button && ($0.accessibilityTitle() == title || $0.accessibilityLabel() == title)
        }
        let button = try #require(match, "The help button was not mounted", sourceLocation: location)
        let mounted = button.window === host.window && !button.isHiddenOrHasHiddenAncestor && !button.bounds.isEmpty
        try #require(mounted && button.isEnabled && button.isAccessibilityElement(), sourceLocation: location)
        let pressed = button.accessibilityPerformPress()
        try #require(pressed)
    }

    private func waitForText(
        _ markers: [Marker], in host: NSView, location: SourceLocation = #_sourceLocation,
        when ready: () -> Bool = { true }
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while true {
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            var labels: [String] = []
            for element in HostedView.elements(in: host) {
                let value = element.accessibilityValue()
                labels.append(contentsOf: [
                    element.accessibilityTitle(), element.accessibilityLabel(), value as? String,
                    (value as? NSAttributedString)?.string,
                ].compactMap { $0 })
            }
            let text = labels.joined(separator: "\n")
            let missing = markers.filter { !text.contains($0.text) }
            let opened = ready()
            if opened && missing.isEmpty { return }
            if ContinuousClock.now >= deadline {
                if !opened {
                    Issue.record("Unexpected number of help window requests", sourceLocation: location)
                }
                if labels.isEmpty {
                    Issue.record("No accessible help content was mounted")
                }
                for marker in missing {
                    Issue.record("The selected help topic is missing text", sourceLocation: marker.location)
                }
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
