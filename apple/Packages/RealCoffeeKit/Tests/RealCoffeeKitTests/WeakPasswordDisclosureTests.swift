import Testing
@testable import RealCoffeeKit

struct WeakPasswordDisclosureTests {
    @Test
    func aWeakPasswordShowsItsStrength() {
        #expect(WeakPasswordDisclosure.strength(for: "password") != nil)
    }

    @Test
    func aStrongPasswordShowsNothing() {
        #expect(WeakPasswordDisclosure.strength(for: "vK9#mQ2$xL7!pR4&wZ8^nB3*") == nil)
    }

    @Test
    func theDecisionFollowsWatchtowersWeakFlag() {
        for password in ["a", "password", "correct horse battery", "Tr0ub4dor&3", "vK9#mQ2$xL7!pR4&wZ8^nB3*"] {
            let assessment = RealCoffeeCore.assessPassword(password)
            #expect((WeakPasswordDisclosure.strength(for: password) != nil) == assessment.isWeak)
        }
    }
}
