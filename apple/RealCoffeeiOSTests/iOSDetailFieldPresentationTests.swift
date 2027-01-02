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
        let grouped = presentation.displayed == "4111 1111 1111 4242"
        let unchanged = presentation.copied == Self.stored
        #expect(grouped)
        #expect(unchanged)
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
        let unchanged = harness.pasteboard.string == Self.stored
        let distinct = harness.pasteboard.string != presentation.displayed
        #expect(unchanged)
        #expect(distinct)
    }

    @Test
    @MainActor
    func aCardWithABrandAndNoNumberShowsTheBrandRow() {
        for number: String? in [nil, ""] {
            let brand = iOSCardBrand("Visa", hasNumber: number?.isEmpty == false)
            #expect(brand?.brandRow == "Visa")
            #expect(brand?.image == nil)
        }
    }

    @Test
    @MainActor
    func aCardWithAMarkOrWithoutABrandShowsNoBrandRow() {
        let card = iOSCardBrand("Visa", hasNumber: true)
        #expect(card?.image != nil)
        #expect(card?.brandRow == nil)
        for hasNumber in [true, false] {
            for stored: String? in [nil, "", "  \n"] {
                #expect(iOSCardBrand(stored, hasNumber: hasNumber) == nil)
            }
        }
    }
}
