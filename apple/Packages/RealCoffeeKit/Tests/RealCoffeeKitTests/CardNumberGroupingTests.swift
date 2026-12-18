import Testing
@testable import RealCoffeeKit

struct CardNumberGroupingTests {
    @Test
    func sixteenDigitsGroupAsFourFourFourFour() {
        #expect(CardNumberGrouping.grouped("4111111111114242") == "4111 1111 1111 4242")
    }

    @Test
    func fifteenDigitsGroupAsFourSixFive() {
        #expect(CardNumberGrouping.grouped("378282246310005") == "3782 822463 10005")
    }

    @Test
    func nineteenDigitsGroupAsFourFourFourFourThree() {
        #expect(CardNumberGrouping.grouped("6212345678901234567") == "6212 3456 7890 1234 567")
    }

    @Test
    func aValueWithNonDigitsIsReturnedAsStored() {
        #expect(CardNumberGrouping.grouped("4111-1111-1111-4242") == "4111-1111-1111-4242")
        #expect(CardNumberGrouping.grouped("4111 1111 1111 4242") == "4111 1111 1111 4242")
        #expect(CardNumberGrouping.grouped("41111111X1114242") == "41111111X1114242")
    }

    @Test
    func anEmptyValueStaysEmpty() {
        #expect(CardNumberGrouping.grouped("").isEmpty)
    }
}
