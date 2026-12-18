import Foundation
import RealCoffeeKit
import Testing
@testable import RealCoffeeiOS

@Suite
struct iOSDetailFieldPresentationTests {
    private static let stored = "4111111111114242"

    @Test
    func theDisplayedNumberIsGroupedAndTheCopiedValueIsTheStoredOne() {
        let presentation = iOSDetailFieldPresentation(value: Self.stored, format: CardNumberGrouping.grouped)
        #expect(presentation.displayed == "4111 1111 1111 4242")
        #expect(presentation.copied == Self.stored)
    }

    @Test
    func aRowWithoutAFormatDisplaysAndCopiesTheStoredValue() {
        let presentation = iOSDetailFieldPresentation(value: "alice")
        #expect(presentation.displayed == "alice")
        #expect(presentation.copied == "alice")
    }

    @Test
    @MainActor
    func copyingTheNumberPutsTheStoredValueOnThePasteboard() throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        let banner = ClipboardBannerController()
        let presentation = iOSDetailFieldPresentation(value: Self.stored, format: CardNumberGrouping.grouped)
        banner.copySensitive(presentation.copied, label: "Card Number", store: harness.store)
        #expect(harness.pasteboard.string == Self.stored)
        #expect(harness.pasteboard.string != presentation.displayed)
    }
}
