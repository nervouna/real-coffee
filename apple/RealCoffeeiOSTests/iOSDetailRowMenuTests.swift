import Foundation
import Testing
@testable import RealCoffeeiOS

@Suite
struct iOSDetailRowMenuTests {
    @Test
    func variableActionsDoNotRequireTheValueOrExposeALink() {
        let hidden = iOSDetailRowMenu(variableIsRevealed: false)
        let visible = iOSDetailRowMenu(variableIsRevealed: true)
        #expect(hidden.value.isEmpty)
        #expect(visible.value.isEmpty)
        #expect(hidden.openURL == nil)
        #expect(hidden.tapAction == .copyValue)
        #expect(visible.tapAction == .copyValue)
        #expect(hidden.actions == [.copyValue, .copyAssignment, .reveal])
        #expect(visible.actions == [.copyValue, .copyAssignment, .hide])
        #expect(hidden.actions.map(\.title) == ["Copy Value", "Copy KEY=VALUE", "Reveal"])
        #expect(visible.action(.showInLargeType) == nil)
    }

    @Test
    func aPlainValueOffersCopy() {
        let menu = iOSDetailRowMenu(value: "alice")
        #expect(menu.actions == [.copy])
    }

    @Test
    func aHiddenSecretOffersCopyAndReveal() {
        let menu = iOSDetailRowMenu(value: "hunter2", isSecret: true, isRevealed: false)
        #expect(menu.actions == [.copy, .reveal])
    }

    @Test
    func aRevealedSecretOffersCopyAndHide() {
        let menu = iOSDetailRowMenu(value: "hunter2", isSecret: true, isRevealed: true)
        #expect(menu.actions == [.copy, .hide])
    }

    @Test
    func anHttpsWebsiteOffersOpenAndCopy() {
        let menu = iOSDetailRowMenu(kind: .link, value: "https://example.com")
        #expect(menu.actions == [.open, .copy])
        #expect(menu.openURL == URL(string: "https://example.com"))
    }

    @Test
    func anHttpWebsiteOffersOpenAndCopy() {
        let menu = iOSDetailRowMenu(kind: .link, value: "http://example.com")
        #expect(menu.actions == [.open, .copy])
    }

    @Test
    func aNonWebWebsiteOffersCopyOnly() {
        #expect(iOSDetailRowMenu(kind: .link, value: "ssh://host").actions == [.copy])
        #expect(iOSDetailRowMenu(kind: .link, value: "example.com").actions == [.copy])
        #expect(iOSDetailRowMenu(kind: .link, value: "example.com").openURL == nil)
    }

    @Test
    func aFieldValueNeverOffersOpen() {
        let menu = iOSDetailRowMenu(kind: .field, value: "https://example.com")
        #expect(menu.actions == [.copy])
    }

    @Test
    func anEmptyValueOffersNothing() {
        #expect(iOSDetailRowMenu(value: "").actions.isEmpty)
        #expect(iOSDetailRowMenu(value: "", isSecret: true, offersLargeType: true).actions.isEmpty)
        #expect(iOSDetailRowMenu(kind: .link, value: "").actions.isEmpty)
    }

    @Test
    func largeTypeComesLastAndKeepsTheOtherActions() {
        let hidden = iOSDetailRowMenu(value: "hunter2", isSecret: true, isRevealed: false, offersLargeType: true)
        #expect(hidden.actions == [.copy, .reveal, .showInLargeType])
        let revealed = iOSDetailRowMenu(value: "hunter2", isSecret: true, isRevealed: true, offersLargeType: true)
        #expect(revealed.actions == [.copy, .hide, .showInLargeType])
        let plain = iOSDetailRowMenu(value: "4111", offersLargeType: true)
        #expect(plain.actions == [.copy, .showInLargeType])
    }

    @Test
    func tappingAWebsiteWithAnHttpOrHttpsAddressOpensIt() {
        #expect(iOSDetailRowMenu(kind: .link, value: "https://example.com").tapAction == .open)
        #expect(iOSDetailRowMenu(kind: .link, value: "http://example.com").tapAction == .open)
        #expect(iOSDetailRowMenu(kind: .link, value: "HTTPS://example.com").tapAction == .open)
    }

    @Test
    func tappingAWebsiteWithAnyOtherStringCopiesIt() {
        #expect(iOSDetailRowMenu(kind: .link, value: "ssh://host").tapAction == .copy)
        #expect(iOSDetailRowMenu(kind: .link, value: "ftp://host").tapAction == .copy)
        #expect(iOSDetailRowMenu(kind: .link, value: "example.com").tapAction == .copy)
        #expect(iOSDetailRowMenu(kind: .link, value: "androidapp://io.example").tapAction == .copy)
    }

    @Test
    func tappingAFieldCopiesEvenWhenTheValueIsAWebAddressOrHidden() {
        #expect(iOSDetailRowMenu(kind: .field, value: "https://example.com").tapAction == .copy)
        #expect(iOSDetailRowMenu(value: "hunter2", isSecret: true, isRevealed: false).tapAction == .copy)
    }

    @Test
    func tappingARowWithoutAValueDoesNothing() {
        #expect(iOSDetailRowMenu(value: "").tapAction == nil)
        #expect(iOSDetailRowMenu(kind: .link, value: "").tapAction == nil)
    }
}
