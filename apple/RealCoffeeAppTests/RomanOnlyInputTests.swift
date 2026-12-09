import AppKit
import SwiftUI
import Testing
@testable import RealCoffee

@Suite
@MainActor
struct RomanOnlyInputTests {
    private struct Harness {
        let window: NSWindow
        let secure: NSSecureTextField
        let plain: NSTextField
    }

    private static func makeWindow() -> NSWindow {
        NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
    }

    private static func harness() -> Harness {
        let window = makeWindow()
        let secure = NSSecureTextField(frame: NSRect(x: 10, y: 70, width: 200, height: 24))
        let plain = NSTextField(frame: NSRect(x: 10, y: 20, width: 200, height: 24))
        window.contentView?.addSubview(secure)
        window.contentView?.addSubview(plain)
        return Harness(window: window, secure: secure, plain: plain)
    }

    private static func allowedLocales(in window: NSWindow) -> [String]? {
        (window.firstResponder as? NSTextView)?.inputContext?.allowedInputSourceLocales
    }

    @Test
    func controllerRestrictsFocusedSecureFieldToRomanInputSources() {
        let harness = Self.harness()
        RomanOnlyInputController.install(on: harness.window)
        harness.window.makeFirstResponder(harness.secure)
        #expect(Self.allowedLocales(in: harness.window) == [NSAllRomanInputSourcesLocaleIdentifier])
    }

    @Test
    func leavingTheSecureFieldLiftsTheRestriction() {
        let harness = Self.harness()
        RomanOnlyInputController.install(on: harness.window)
        harness.window.makeFirstResponder(harness.secure)
        harness.window.makeFirstResponder(harness.plain)
        #expect(Self.allowedLocales(in: harness.window) == nil)
    }

    @Test
    func plainFieldIsNeverRestricted() {
        let harness = Self.harness()
        RomanOnlyInputController.install(on: harness.window)
        harness.window.makeFirstResponder(harness.plain)
        #expect(Self.allowedLocales(in: harness.window) == nil)
    }

    @Test
    func modifierRestrictsSwiftUISecureField() throws {
        let window = Self.makeWindow()
        let host = NSHostingView(
            rootView: SecureField("Password", text: .constant("")).romanOnlyInput()
        )
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        host.layoutSubtreeIfNeeded()
        let field = try #require(Self.firstSecureField(in: host))
        window.makeFirstResponder(field)
        #expect(Self.allowedLocales(in: window) == [NSAllRomanInputSourcesLocaleIdentifier])
        window.makeFirstResponder(nil)
        #expect(Self.allowedLocales(in: window) == nil)
    }

    @Test
    func controllerStaysReleasedWhileItsWindowIsNotKey() throws {
        let harness = Self.harness()
        let other = Self.harness()
        RomanOnlyInputController.install(on: harness.window)
        harness.window.makeFirstResponder(harness.secure)
        #expect(Self.allowedLocales(in: harness.window) == [NSAllRomanInputSourcesLocaleIdentifier])
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: harness.window)
        #expect(Self.allowedLocales(in: harness.window) == nil)
        other.window.makeFirstResponder(other.plain)
        let otherEditor = try #require(other.window.firstResponder as? NSTextView)
        NotificationCenter.default.post(name: NSTextView.didChangeSelectionNotification, object: otherEditor)
        #expect(Self.allowedLocales(in: harness.window) == nil)
        harness.window.makeFirstResponder(harness.plain)
        harness.window.makeFirstResponder(harness.secure)
        #expect(Self.allowedLocales(in: harness.window) == nil)
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: harness.window)
        #expect(Self.allowedLocales(in: harness.window) == [NSAllRomanInputSourcesLocaleIdentifier])
    }

    private static func firstSecureField(in view: NSView) -> NSSecureTextField? {
        if let field = view as? NSSecureTextField {
            return field
        }
        for subview in view.subviews {
            if let found = firstSecureField(in: subview) {
                return found
            }
        }
        return nil
    }
}
