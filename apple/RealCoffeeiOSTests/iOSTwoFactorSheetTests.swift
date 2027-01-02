import RealCoffeeKit
import SwiftUI
import XCTest
@testable import RealCoffeeiOS

final class iOSTwoFactorSheetTests: XCTestCase {
    @MainActor
    func testTwoFactorSheet() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        harness.engine.requireTwoFactorOnFirstSignIn = true
        let auth = AuthViewModel()
        auth.email = "alice@example.com"
        auth.masterPassword = harness.engine.expectedMasterPassword
        await auth.signIn(store: harness.store)
        XCTAssertTrue(auth.isTwoFactorSheetPresented)

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKey()
        }
        let sheet = iOSTwoFactorChallengeSheet(
            store: harness.store, authViewModel: auth, userDefaults: harness.userDefaults
        )
        window.rootViewController = UIHostingController(rootView: sheet)
        window.makeKeyAndVisible()
        try await waitUntil { self.field(in: window)?.isFirstResponder == true }
        XCTAssertTrue(auth.twoFactorCode.isEmpty)
        try await checkAppearances(window, state: "empty")
        let entry = try XCTUnwrap(field(in: window))
        XCTAssertEqual(entry.keyboardType, .numberPad)
        XCTAssertEqual(entry.textContentType, .oneTimeCode)

        let challengeEpoch = harness.store.sessionEpoch
        entry.insertText("9a9 9-99")
        try await waitUntil { auth.twoFactorCode == "99999" }
        XCTAssertNil(harness.engine.lastTwoFactorCode)
        XCTAssertEqual(harness.store.sessionEpoch, challengeEpoch)
        entry.insertText("9")
        do {
            defer {
                let current = field(in: window)
                let submitted = harness.engine.lastTwoFactorCode == "999999"
                let rejected = auth.errorMessage == "invalid 2FA code"
                let cleared = auth.twoFactorCode.isEmpty
                let emptyField = current?.text == ""
                let focused = current?.isFirstResponder == true
                let enabled = current?.isEnabled == true
                let sameField = current === entry
                print("challenge submitted=\(submitted) rejected=\(rejected) cleared=\(cleared) " +
                    "emptyField=\(emptyField) focused=\(focused) enabled=\(enabled) sameField=\(sameField)")
            }
            try await waitUntil {
                guard let current = self.field(in: window) else { return false }
                return auth.errorMessage != nil && current.isFirstResponder &&
                    auth.twoFactorCode.isEmpty && current.text == ""
            }
        }
        XCTAssertEqual(auth.errorMessage, "invalid 2FA code")
        XCTAssertEqual(harness.engine.lastTwoFactorCode, "999999")
        XCTAssertTrue(auth.twoFactorCode.isEmpty)
        XCTAssertEqual(field(in: window)?.text, "")
        XCTAssertEqual(harness.store.status, .signedOut)
        XCTAssertEqual(harness.store.sessionEpoch, challengeEpoch &+ 1)
        try await checkAppearances(window, state: "rejected")

        sheet.selectProvider(.email)
        XCTAssertTrue(auth.selectedTwoFactorProvider == .email)
        let size = UIContentSizeCategory.accessibilityExtraExtraExtraLarge
        window.traitOverrides.preferredContentSizeCategory = size
        let retry = try await focusedField(in: window, style: .dark, size: size)
        checkDigitBounds(retry, in: window, columns: 3)
        XCTAssertTrue(retry.isFirstResponder)
        XCTAssertEqual(retry.keyboardType, .numberPad)
        retry.insertText("12 34-56 78")
        try await waitUntil { !auth.isTwoFactorSheetPresented }
        XCTAssertEqual(harness.store.status, .unlocked)
        XCTAssertNil(auth.errorMessage)
        XCTAssertEqual(harness.engine.lastTwoFactorCode, "123456")
        XCTAssertEqual(harness.engine.syncCallCount, 1)
        XCTAssertEqual(harness.store.sessionEpoch, challengeEpoch &+ 2)
    }

    @MainActor
    private func checkDigitBounds(_ field: UITextField, in window: UIWindow, columns: CGFloat) {
        let frame = field.convert(field.bounds, to: window)
        XCTAssertGreaterThan(frame.width, 0)
        XCTAssertGreaterThan(frame.height, 0)
        XCTAssertLessThanOrEqual(frame.width, columns * 72 + (columns - 1) * 8 + 1)
        XCTAssertEqual(frame.midX, window.bounds.midX, accuracy: 1)
    }

    @MainActor
    private func field(in view: UIView) -> UITextField? {
        if let field = view as? UITextField { return field }
        for child in view.subviews {
            if let field = field(in: child) { return field }
        }
        return nil
    }

    @MainActor
    private func waitUntil(
        file: StaticString = #filePath, line: UInt = #line, _ predicate: () -> Bool
    ) async throws {
        for _ in 0..<100 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("Timed out waiting for the verification sheet", file: file, line: line)
        throw CancellationError()
    }

    @MainActor
    private func focusedField(
        in window: UIWindow, style: UIUserInterfaceStyle, size: UIContentSizeCategory,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws -> UITextField {
        let deadline = ContinuousClock.now + .milliseconds(500)
        var previous: UITextField?
        var previousFrame = CGRect.null
        repeat {
            window.layoutIfNeeded()
            if let current = field(in: window), current.window === window, current.isFirstResponder,
               current.traitCollection.userInterfaceStyle == style,
               current.traitCollection.preferredContentSizeCategory == size {
                let frame = current.convert(current.bounds, to: window)
                if current === previous, !frame.isEmpty, frame == previousFrame { return current }
                previous = current
                previousFrame = frame
            } else {
                previous = nil
            }
            try await ContinuousClock().sleep(until: min(deadline, .now + .milliseconds(25)))
        } while ContinuousClock.now < deadline
        XCTFail("Verification field did not settle with focus and the requested traits", file: file, line: line)
        throw CancellationError()
    }

    @MainActor
    private func checkAppearances(_ window: UIWindow, state: String) async throws {
        for style in [UIUserInterfaceStyle.light, .dark] {
            window.overrideUserInterfaceStyle = style
            let entry = try await focusedField(
                in: window, style: style, size: window.traitCollection.preferredContentSizeCategory
            )
            XCTAssertEqual(window.traitCollection.userInterfaceStyle, style)
            XCTAssertEqual(entry.text, "")
            XCTAssertTrue(entry.isFirstResponder)
            checkDigitBounds(entry, in: window, columns: 6)
            #if TWO_FACTOR_SHEET_REVIEW
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                XCTAssertTrue(window.drawHierarchy(in: window.bounds, afterScreenUpdates: true))
            }
            let attachment = XCTAttachment(data: try XCTUnwrap(image.pngData()), uniformTypeIdentifier: "public.png")
            let appearance = style == .light ? "light" : "dark"
            attachment.name = "two-factor-\(state)-\(appearance)"
            attachment.lifetime = .keepAlways
            add(attachment)
            #endif
        }
    }
}
