import Foundation
import Testing
@testable import RealCoffeeiOS

@Suite
@MainActor
struct iOSGeneratorOptionsTests {
    private func withOptions(_ body: (UserDefaults) -> Void) {
        let name = "iOSGeneratorOptionsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        body(defaults)
    }

    @Test
    func storedOptionsMapOffAndZeroToDistinctCounts() {
        withOptions { defaults in
            defaults.set(false, forKey: "generator.includeDigits")
            defaults.set(5, forKey: "generator.minDigits")
            defaults.set(true, forKey: "generator.includeSymbols")
            defaults.set(0, forKey: "generator.minSymbols")
            defaults.set(3, forKey: "generator.minUppercase")
            let model = GeneratorViewModel(defaults: defaults)
            model.prepareCounts()
            #expect(model.count(for: .digits) == 0)
            #expect(model.count(for: .symbols) == 1)
            #expect(model.count(for: .uppercase) == 3)
            #expect(!model.includeDigits)
            #expect(model.minSymbols == 1)
            model.setCount(1, for: .digits)
            let restored = GeneratorViewModel(defaults: defaults)
            #expect(restored.includeDigits)
            #expect(restored.minDigits == 1)
        }
    }

    @Test
    func lastEnabledSetCannotTurnOffUntilAnotherSetIsEnabled() {
        withOptions { defaults in
            let model = GeneratorViewModel(defaults: defaults)
            for group in GeneratorViewModel.CharacterClass.allCases {
                model.setCount(1, for: group)
                for other in GeneratorViewModel.CharacterClass.allCases where other != group {
                    model.setCount(0, for: other)
                    #expect(model.count(for: other) == 0)
                    #expect(model.countRange(for: other).contains(1))
                }
                #expect(model.countRange(for: group).lowerBound == 1)
                model.setCount(0, for: group)
                #expect(model.count(for: group) == 1)
            }
        }
    }

    @Test
    func countsFitWhenRaisedOrWhenThePasswordGetsShorter() {
        withOptions { defaults in
            let model = GeneratorViewModel(defaults: defaults)
            model.setPasswordLength(128)
            model.setCount(125, for: .uppercase)
            #expect(model.countRange(for: .symbols) == 0...1)
            model.setCount(2, for: .symbols)
            #expect(model.count(for: .symbols) == 1)
            model.setPasswordLength(8)
            #expect(model.count(for: .uppercase) == 5)
            #expect(model.count(for: .lowercase) == 1)
            #expect(model.count(for: .digits) == 1)
            #expect(model.count(for: .symbols) == 1)
            model.setCount(0, for: .digits)
            model.setCount(6, for: .uppercase)
            #expect(model.countRange(for: .digits) == 0...0)
            model.setCount(1, for: .digits)
            #expect(!model.includeDigits)
            model.regenerate()
            #expect(model.errorMessage == nil)
            #expect(model.generatedValue.count == 8)
        }
    }

    @Test
    func mappingReservesOneForEveryEnabledSetEvenAtCapacity() {
        withOptions { defaults in
            defaults.set(8, forKey: "generator.length")
            defaults.set(8, forKey: "generator.minUppercase")
            defaults.set(0, forKey: "generator.minLowercase")
            defaults.set(0, forKey: "generator.minDigits")
            defaults.set(0, forKey: "generator.minSymbols")
            let model = GeneratorViewModel(defaults: defaults)
            model.prepareCounts()
            #expect(model.minUppercase == 5)
            #expect(model.minLowercase == 1)
            #expect(model.minDigits == 1)
            #expect(model.minSymbols == 1)
            #expect(model.errorMessage == nil)
        }
    }
}
