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
        let host = NSHostingView(rootView: HostedHelp(openWindow: openWindow))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 440),
            styleMask: .titled, backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.sharingType = .none
        window.contentView = host
        window.orderBack(nil)
        return (window, host)
    }

    @Test
    func menuSelectsEachGuideInTheSameHostedWindowAndKeepsShortcutsSeparate() async throws {
        var opened: [String] = []
        let (window, host) = hostHelp { opened.append($0) }
        defer { window.close() }
        try await waitForText(["Help topic", "What would you like to do?"], in: host)
        let chrome = [
            "Google Chrome only", "Settings", SettingsTab.browserBridge.title, "Install Host Manifest",
            "Installed browsers", "Extension folder", "Reveal in Finder", "chrome://extensions",
            "Developer mode", "Load unpacked", "ChromeExtension", "Transport", "Desktop Bridge only",
        ]
        let autoFill = [
            "System Settings", "AutoFill & Passwords", "search System Settings",
            "AutoFill Passwords and Passkeys", "Real Coffee AutoFill",
        ]
        let gettingStarted = [
            "three fields", "existing", "Server URL", "Email", "Sign In", "Two-Factor Verification",
            "Find in Vault", "View > Show Details", "Lock Vault",
        ]
        let guides: [(String, [String])] = [
            ("Getting Started", gettingStarted),
            ("Google Chrome Guide", chrome),
            ("AutoFill Guide", autoFill),
            ("Google Chrome Guide", chrome),
            ("AutoFill Guide", autoFill),
            ("Acknowledgements", ["Sparkle", "UniFFI"]),
            ("Real Coffee Help", ["What would you like to do?"]),
            ("Real Coffee Help", ["What would you like to do?"]),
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
        try await waitForText(["What would you like to do?"], in: host) { opened.count == guides.count + 1 }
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
        try await waitForText(["What would you like to do?"], in: host)
        let copies = harness.pasteboard.changeCount
        try press("Getting Started", in: host)
        try await waitForText(["Server URL"], in: host)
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
        try await waitForText(["Install Host Manifest"], in: host)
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

    private func elements(in host: NSView) -> [any NSAccessibilityProtocol] {
        var result: [any NSAccessibilityProtocol] = []
        var visited = Set<ObjectIdentifier>()
        var pending: [Any] = [host]
        while let node = pending.popLast() {
            guard let element = node as? any NSAccessibilityProtocol,
                  visited.insert(ObjectIdentifier(element)).inserted else { continue }
            result.append(element)
            pending.append(contentsOf: element.accessibilityChildren() ?? [])
        }
        return result
    }

    private func press(_ title: String, in host: NSView) throws {
        let button = try #require(elements(in: host).first {
            $0.accessibilityRole() == .button && ($0.accessibilityTitle() == title || $0.accessibilityLabel() == title)
        })
        let pressed = button.accessibilityPerformPress()
        try #require(pressed)
    }

    private func waitForText(_ markers: [String], in host: NSView, when ready: () -> Bool = { true }) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            var labels: [String] = []
            for element in elements(in: host) {
                let value = element.accessibilityValue()
                labels.append(contentsOf: [
                    element.accessibilityTitle(), element.accessibilityLabel(), value as? String,
                    (value as? NSAttributedString)?.string,
                ].compactMap { $0 })
            }
            let text = labels.joined(separator: "\n")
            if ready(), markers.allSatisfy({ text.contains($0) }) { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("The selected help topic did not appear")
    }
}
