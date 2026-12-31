import SwiftUI
import XCTest
@testable import RealCoffeeiOS

final class iOSGeneratorMetricsTests: XCTestCase {
    @MainActor
    func testDynamicTypeScalesMonospacedOutputWithoutRegenerating() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        window.traitOverrides.preferredContentSizeCategory = .large
        let generator = iOSGeneratorView(store: harness.store, defaults: harness.userDefaults)
        window.rootViewController = UIHostingController(rootView: generator)
        window.isHidden = false

        let initial = try await output(in: window)
        let value = try XCTUnwrap(initial.text)
        let font = try XCTUnwrap(initial.font)
        let height = initial.bounds.height
        XCTAssertFalse(value.isEmpty)
        XCTAssertEqual(font.pointSize, 20)

        window.traitOverrides.preferredContentSizeCategory = .accessibilityMedium
        let scaled = try await output(in: window, largerThan: font.pointSize, tallerThan: height)
        XCTAssertTrue(scaled.text == value)
        XCTAssertGreaterThan(scaled.bounds.height, height)
    }

    @MainActor
    private func output(
        in window: UIWindow, largerThan size: CGFloat = 0, tallerThan height: CGFloat = 0
    ) async throws -> UITextView {
        let deadline = ContinuousClock.now + .seconds(4)
        repeat {
            window.layoutIfNeeded()
            if let view = outputView(in: window), let font = view.font,
               font.pointSize > size, view.bounds.height > height, view.bounds.width > 0 {
                XCTAssertEqual(font, UIFont.monospacedSystemFont(ofSize: font.pointSize, weight: .regular))
                XCTAssertTrue(view.isSelectable)
                XCTAssertFalse(view.isEditable)
                XCTAssertFalse(view.isScrollEnabled)
                return view
            }
            try await Task.sleep(for: .milliseconds(50))
        } while ContinuousClock.now < deadline
        XCTFail("The generator output did not adopt the requested text size")
        throw CancellationError()
    }

    @MainActor
    private func outputView(in view: UIView) -> UITextView? {
        if let text = view as? UITextView, text.accessibilityIdentifier == "generatorOutput" { return text }
        for child in view.subviews {
            if let output = outputView(in: child) { return output }
        }
        return nil
    }
}
