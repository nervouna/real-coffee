import Foundation
import Testing
@testable import RealCoffeeKit

struct VaultDateDisplayTests {
    private let locale = Locale(identifier: "en_US_POSIX")
    private let timeZone = TimeZone(identifier: "Asia/Shanghai")!

    private func display(_ raw: String) -> String {
        vaultDateDisplayText(raw, locale: locale, timeZone: timeZone)
    }

    @Test(arguments: [
        "2026-12-08T14:29:49.280447Z",
        "2026-12-08T14:29:49.280Z",
        "2026-12-08T14:29:49Z",
    ])
    func parsesAndShowsLocalDateAndTime(raw: String) {
        let text = display(raw)
        #expect(text.contains("Dec 8, 2026"))
        #expect(text.contains("10:29"))
        #expect(!text.contains(":49"))
    }

    @Test(arguments: ["not a date", ""])
    func unparseableStringIsReturnedUnchanged(raw: String) {
        #expect(display(raw) == raw)
    }
}
