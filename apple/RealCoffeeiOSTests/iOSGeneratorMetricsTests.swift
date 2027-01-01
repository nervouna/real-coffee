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

        let initial = try await output(in: window, category: .large)
        let value = try XCTUnwrap(initial.text)
        let font = try XCTUnwrap(initial.font)
        let height = initial.bounds.height
        XCTAssertFalse(value.isEmpty)
        XCTAssertEqual(font.pointSize, 20)

        window.traitOverrides.preferredContentSizeCategory = .accessibilityMedium
        let scaled = try await output(
            in: window, category: .accessibilityMedium, largerThan: font.pointSize, tallerThan: height
        )
        XCTAssertTrue(scaled.text == value)
        XCTAssertGreaterThan(try XCTUnwrap(scaled.font).pointSize, font.pointSize)
        XCTAssertGreaterThan(scaled.bounds.height, height)
    }

    @MainActor
    private func output(
        in window: UIWindow, category: UIContentSizeCategory, largerThan size: CGFloat = 0, tallerThan height: CGFloat = 0,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws -> UITextView {
        let deadline = ContinuousClock.now + .seconds(4)
        var previous: CGSize?
        repeat {
            window.layoutIfNeeded()
            let view = outputView(in: window)
            if let view, let font = view.font,
               view.traitCollection.preferredContentSizeCategory == category,
               font.pointSize > size, view.bounds.height > height, view.bounds.width > 0,
               previous == view.bounds.size {
                XCTAssertEqual(font, UIFont.monospacedSystemFont(ofSize: font.pointSize, weight: .regular))
                let rendered = try XCTUnwrap(view.attributedText)
                XCTAssertGreaterThan(rendered.length, 0)
                let range = NSRange(location: 0, length: rendered.length)
                rendered.enumerateAttribute(.font, in: range) { attribute, _, _ in
                    XCTAssertEqual(attribute as? UIFont, font)
                }
                rendered.enumerateAttribute(.paragraphStyle, in: range) { attribute, _, _ in
                    XCTAssertEqual((attribute as? NSParagraphStyle)?.lineBreakMode, .byCharWrapping)
                }
                XCTAssertTrue(view.isSelectable)
                XCTAssertFalse(view.isEditable)
                XCTAssertFalse(view.isScrollEnabled)
                return view
            }
            previous = view?.bounds.size
            try await Task.sleep(for: .milliseconds(50))
        } while ContinuousClock.now < deadline
        let view = try XCTUnwrap(outputView(in: window), file: file, line: line)
        XCTAssertEqual(view.traitCollection.preferredContentSizeCategory, category)
        XCTAssertGreaterThan(try XCTUnwrap(view.font).pointSize, size)
        XCTAssertGreaterThan(view.bounds.height, height)
        XCTFail("The generator output did not settle", file: file, line: line)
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
