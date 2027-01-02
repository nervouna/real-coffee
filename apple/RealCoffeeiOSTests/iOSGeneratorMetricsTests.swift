import SwiftUI
import XCTest
@testable import RealCoffeeiOS

final class iOSGeneratorMetricsTests: XCTestCase {
    @MainActor
    private func makeWindow() throws -> UIWindow {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return UIWindow(windowScene: try XCTUnwrap(scenes.first))
    }

    @MainActor
    func testDynamicTypeScalesMonospacedOutputWithoutRegenerating() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        let window = try makeWindow()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        window.traitOverrides.preferredContentSizeCategory = .large
        let generator = iOSGeneratorView(store: harness.store, defaults: harness.userDefaults)
        let root = UIViewController()
        let host = UIHostingController(rootView: generator)
        window.rootViewController = root
        root.addChild(host)
        host.view.frame = window.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        root.view.addSubview(host.view)
        host.didMove(toParent: root)
        window.isHidden = false

        let initial = try await output(in: host.view, window: window, category: .large)
        let value = try XCTUnwrap(initial.text)
        let font = try XCTUnwrap(initial.font)
        let height = initial.bounds.height
        XCTAssertFalse(value.isEmpty)
        XCTAssertEqual(font.pointSize, 20)

        window.traitOverrides.preferredContentSizeCategory = .accessibilityMedium
        let scaled = try await output(
            in: host.view, window: window, category: .accessibilityMedium, largerThan: font.pointSize, tallerThan: height
        )
        XCTAssertTrue(scaled.text == value)
        XCTAssertGreaterThan(try XCTUnwrap(scaled.font).pointSize, font.pointSize)
        XCTAssertGreaterThan(scaled.bounds.height, height)
    }

    private struct OutputSamples {
        private var previous: (view: UITextView, size: CGSize, pointSize: CGFloat)?

        @MainActor
        mutating func stable(
            _ candidate: UITextView?, in host: UIView, window: UIWindow, category: UIContentSizeCategory,
            largerThan size: CGFloat = 0, tallerThan height: CGFloat = 0
        ) -> Bool {
            guard let view = candidate, let font = view.font,
                  host.window === window, view.window === window, view.isDescendant(of: host),
                  view.traitCollection.preferredContentSizeCategory == category,
                  font.pointSize > size, view.bounds.height > height, view.bounds.width > 0
            else {
                previous = nil
                return false
            }
            let last = previous
            previous = (view, view.bounds.size, font.pointSize)
            return last?.view === view && last?.size == view.bounds.size && last?.pointSize == font.pointSize
        }
    }

    @MainActor
    func testOutputSamplesRejectDetachedAndReplacedViews() throws {
        let window = try makeWindow()
        let root = UIViewController()
        window.rootViewController = root
        window.traitOverrides.preferredContentSizeCategory = .large
        window.isHidden = false
        window.layoutIfNeeded()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let host = UIView(frame: window.bounds)
        let frame = CGRect(x: 0, y: 0, width: 300, height: 100)
        let first = UITextView(frame: frame)
        let second = UITextView(frame: frame)
        first.font = .monospacedSystemFont(ofSize: 20, weight: .regular)
        second.font = first.font
        host.addSubview(first)
        var samples = OutputSamples()
        @MainActor
        func stable(_ view: UITextView?) -> Bool {
            samples.stable(view, in: host, window: window, category: .large)
        }

        XCTAssertFalse(stable(first))
        root.view.addSubview(host)
        XCTAssertFalse(stable(first))
        XCTAssertTrue(stable(first))
        XCTAssertFalse(stable(nil))
        XCTAssertFalse(stable(first))
        first.removeFromSuperview()
        host.addSubview(second)
        XCTAssertFalse(stable(second))
        XCTAssertTrue(stable(second))
        host.removeFromSuperview()
        XCTAssertFalse(stable(second))
        root.view.addSubview(host)
        XCTAssertFalse(stable(second))
        XCTAssertTrue(stable(second))
        second.bounds.size.height += 1
        XCTAssertFalse(stable(second))
        XCTAssertTrue(stable(second))
    }

    @MainActor
    private func output(
        in host: UIView, window: UIWindow, category: UIContentSizeCategory,
        largerThan size: CGFloat = 0, tallerThan height: CGFloat = 0,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws -> UITextView {
        let deadline = ContinuousClock.now + .seconds(4)
        var samples = OutputSamples()
        host.setNeedsLayout()
        repeat {
            window.layoutIfNeeded()
            host.layoutIfNeeded()
            let view = outputView(in: host)
            let stable = samples.stable(
                view, in: host, window: window, category: category, largerThan: size, tallerThan: height
            )
            if stable, let view, let font = view.font, ContinuousClock.now < deadline {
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
            try await Task.sleep(for: .milliseconds(50))
        } while ContinuousClock.now < deadline
        let view = try XCTUnwrap(outputView(in: host))
        XCTAssertTrue(host.window === window && view.window === window)
        XCTAssertEqual(view.traitCollection.preferredContentSizeCategory, category)
        XCTAssertGreaterThan(try XCTUnwrap(view.font).pointSize, size)
        XCTAssertGreaterThan(view.bounds.width, 0)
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
