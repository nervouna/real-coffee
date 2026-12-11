import Foundation
import Testing
@testable import RealCoffeeKit

struct ExpiringCredentialTextTests {
    private let today = Date(timeIntervalSince1970: 1_796_990_400)

    @Test(arguments: [
        ("2026-12-10", "Expired"),
        ("2020-01-01", "Expired"),
        ("2026-12-11", "Expires today"),
        ("2026-12-12", "Expires in 1 day"),
        ("2026-12-13", "Expires in 2 days"),
        ("2027-01-10", "Expires in 30 days"),
    ])
    func rowTextFollowsDaysUntilExpiry(expiry: String, expected: String) {
        #expect(expiringCredentialRowText(expiry: expiry, today: today) == expected)
    }

    @Test
    func todayIsTheUtcDateNotTheLocalOne() {
        let lateUtc = Date(timeIntervalSince1970: 1_797_033_599)
        #expect(expiringCredentialRowText(expiry: "2026-12-11", today: lateUtc) == "Expires today")
        let nextUtcDay = Date(timeIntervalSince1970: 1_797_033_600)
        #expect(expiringCredentialRowText(expiry: "2026-12-11", today: nextUtcDay) == "Expired")
    }

    @Test
    func unparseableExpiryIsReturnedUnchanged() {
        #expect(expiringCredentialRowText(expiry: "soon", today: today) == "soon")
    }

    @Test(arguments: [
        ("2026-12-10", "Expired"),
        ("2027-01-10", "Expires in 30 days"),
    ])
    func dueTextAppearsWhenPastOrWithinThirtyDays(expiry: String, expected: String) {
        #expect(expiringCredentialDueText(expiry: expiry, today: today) == expected)
    }

    @Test(arguments: ["2027-01-11", "soon"])
    func dueTextIsAbsentBeyondThirtyDaysOrUnparseable(expiry: String) {
        #expect(expiringCredentialDueText(expiry: expiry, today: today) == nil)
    }
}
