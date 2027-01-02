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
        UIView.performWithoutAnimation {
            window.isHidden = false
        }

        let initial = try await output(in: host.view, window: window, category: .large)
        let value = try XCTUnwrap(initial.text)
        let font = try XCTUnwrap(initial.font)
        let height = initial.bounds.height
        XCTAssertFalse(value.isEmpty)
        XCTAssertEqual(font.pointSize, 20)
        try assertPassword(initial, value: value)

        window.traitOverrides.preferredContentSizeCategory = .accessibilityMedium
        let scaled = try await output(
            in: host.view, window: window, category: .accessibilityMedium, largerThan: font.pointSize, tallerThan: height
        )
        XCTAssertTrue(scaled.text == value)
        XCTAssertGreaterThan(try XCTUnwrap(scaled.font).pointSize, font.pointSize)
        XCTAssertGreaterThan(scaled.bounds.height, height)
        try assertPassword(scaled, value: value)
    }

    @MainActor
    func testMountedPreviewAtBothPhoneWidthsPreservesTheFullValue() async throws {
        for width: CGFloat in [402, 440] {
            try await checkPreview(width: width)
        }
    }

    @MainActor
    private func checkPreview(width: CGFloat) async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        let model = GeneratorViewModel(defaults: harness.userDefaults)
        let banner = width == 402 ? ClipboardBannerController() : nil
        defer { banner?.dismiss() }
        var inserted: String?
        let card = GeneratorOutputCard(store: harness.store, viewModel: model, clipboardBanner: banner) {
            inserted = $0
        }
        let window = try makeWindow()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        window.traitOverrides.preferredContentSizeCategory = .large
        let root = UIViewController()
        let host = UIHostingController(rootView: card.padding(.horizontal, iOSLayout.contentInset).frame(width: width))
        window.rootViewController = root
        root.addChild(host)
        host.view.frame = CGRect(x: 0, y: 0, width: width, height: 1200)
        root.view.addSubview(host.view)
        host.didMove(toParent: root)
        UIView.performWithoutAnimation {
            window.isHidden = false
        }

        for category in [UIContentSizeCategory.large, .accessibilityMedium] {
            window.traitOverrides.preferredContentSizeCategory = category
            model.mode = .password
            var initial: CGRect?
            for length in [8, 16, 24, 36, 128] {
                model.setPasswordLength(length)
                model.regenerate()
                let text = try await output(in: host.view, window: window, category: category, expected: model.generatedValue)
                let value = model.generatedValue
                XCTAssertEqual(value.count, length)
                XCTAssertEqual(text.bounds.width, width - 4 * iOSLayout.contentInset, accuracy: 0.5)
                try assertPassword(text, value: value)
                if category == .large {
                    let hidden = text.layoutManager.truncatedGlyphRange(inLineFragmentForGlyphAt: 0)
                    XCTAssertEqual(hidden.length > 0, length > 24)
                }
                let frame = text.convert(text.bounds, to: host.view)
                if let initial {
                    XCTAssertEqual(frame, initial)
                } else {
                    initial = frame
                }
                if length == 128 {
                    let full = NSRange(location: 0, length: value.utf16.count)
                    text.selectedRange = full
                    XCTAssertEqual(text.selectedRange, full)
                    let selection = try XCTUnwrap(text.selectedTextRange)
                    XCTAssertTrue(text.text(in: selection) == value)
                    card.copy()
                    XCTAssertTrue(harness.pasteboard.string == value)
                    card.insert()
                    XCTAssertTrue(inserted == value)
                }
            }
            model.mode = .passphrase
            model.separator = "_"
            model.includeNumber = true
            for count in [3, 20] {
                model.wordCount = count
                model.regenerate()
                let text = try await output(
                    in: host.view, window: window, category: category, expected: model.generatedValue, lineBreak: .byCharWrapping
                )
                XCTAssertEqual(model.generatedValue.split(separator: "_").count, count)
                XCTAssertTrue(text.text == model.generatedValue)
                XCTAssertTrue(text.accessibilityValue == model.generatedValue)
                XCTAssertEqual(text.textContainer.maximumNumberOfLines, 0)
                XCTAssertEqual(text.textContainer.lineBreakMode, .byCharWrapping)
                let manager = text.layoutManager
                manager.ensureLayout(for: text.textContainer)
                let laidOut = manager.glyphRange(for: text.textContainer)
                XCTAssertEqual(laidOut, NSRange(location: 0, length: manager.numberOfGlyphs))
                XCTAssertLessThanOrEqual(manager.usedRect(for: text.textContainer).maxY, text.bounds.height + 0.5)
                var index = 0
                while index < NSMaxRange(laidOut) {
                    var range = NSRange()
                    let used = manager.lineFragmentUsedRect(forGlyphAt: index, effectiveRange: &range)
                    XCTAssertEqual(manager.truncatedGlyphRange(inLineFragmentForGlyphAt: index).length, 0)
                    XCTAssertLessThanOrEqual(used.maxX, text.bounds.width + 0.5)
                    guard NSMaxRange(range) > index else { return XCTFail("Missing passphrase line") }
                    index = NSMaxRange(range)
                }
            }
        }
    }

    @MainActor
    private func assertPassword(_ view: UITextView, value: String) throws {
        XCTAssertTrue(view.text == value)
        XCTAssertTrue(view.accessibilityValue == value)
        let font = try XCTUnwrap(view.font)
        let container = view.textContainer
        XCTAssertEqual(container.maximumNumberOfLines, 1)
        XCTAssertEqual(container.lineBreakMode, .byTruncatingMiddle)
        XCTAssertEqual(view.bounds.height, ceil(font.lineHeight), accuracy: 0.5)
        let manager = view.layoutManager
        manager.ensureLayout(for: container)
        let used = manager.usedRect(for: container)
        XCTAssertFalse(used.isEmpty)
        XCTAssertLessThanOrEqual(used.maxY, view.bounds.height + 0.5)
        XCTAssertLessThanOrEqual(used.maxX, view.bounds.width + 0.5)
        guard manager.numberOfGlyphs > 0 else { throw CancellationError() }
        let hidden = manager.truncatedGlyphRange(inLineFragmentForGlyphAt: 0)
        let width = (value as NSString).size(withAttributes: [.font: font]).width
        if width <= view.bounds.width {
            XCTAssertEqual(hidden.length, 0)
            XCTAssertEqual(manager.glyphRange(for: container).length, manager.numberOfGlyphs)
        } else {
            XCTAssertGreaterThan(hidden.length, 0)
            XCTAssertGreaterThan(hidden.location, 0)
            XCTAssertLessThan(NSMaxRange(hidden), manager.numberOfGlyphs)
        }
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
        in host: UIView, window: UIWindow, category: UIContentSizeCategory, expected: String? = nil,
        lineBreak: NSLineBreakMode = .byTruncatingMiddle, largerThan size: CGFloat = 0, tallerThan height: CGFloat = 0,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws -> UITextView {
        let deadline = ContinuousClock.now + .seconds(4)
        var samples = OutputSamples()
        var observations = 0
        host.setNeedsLayout()
        repeat {
            window.layoutIfNeeded()
            host.layoutIfNeeded()
            let candidate = outputView(in: host)
            let view = expected == nil || candidate?.text == expected ? candidate : nil
            let stable = samples.stable(
                view, in: host, window: window, category: category, largerThan: size, tallerThan: height
            )
            guard ContinuousClock.now < deadline else { break }
            observations += 1
            if stable, let view, let font = view.font {
                XCTAssertEqual(font, UIFont.monospacedSystemFont(ofSize: font.pointSize, weight: .regular))
                let rendered = try XCTUnwrap(view.attributedText)
                XCTAssertGreaterThan(rendered.length, 0)
                let range = NSRange(location: 0, length: rendered.length)
                rendered.enumerateAttribute(.font, in: range) { attribute, _, _ in
                    XCTAssertEqual(attribute as? UIFont, font)
                }
                rendered.enumerateAttribute(.paragraphStyle, in: range) { attribute, _, _ in
                    XCTAssertEqual((attribute as? NSParagraphStyle)?.lineBreakMode, lineBreak)
                }
                XCTAssertTrue(view.isSelectable)
                XCTAssertFalse(view.isEditable)
                XCTAssertFalse(view.isScrollEnabled)
                return view
            }
            try await Task.sleep(for: .milliseconds(50))
        } while ContinuousClock.now < deadline
        XCTAssertGreaterThanOrEqual(observations, 2, "Too few observations within the layout deadline")
        let view = try XCTUnwrap(outputView(in: host))
        XCTAssertTrue(host.window === window && view.window === window)
        if let expected { XCTAssertTrue(view.text == expected) }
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
