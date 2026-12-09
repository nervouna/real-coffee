import Foundation
import RealCoffeeKit
import Testing
@testable import RealCoffee

@Suite
struct GeneratorViewModelTests {
    @Test
    @MainActor
    func generatorProducesValidPasswordsPassphrasesAndAssessment() throws {
        let vm = GeneratorViewModel(defaults: Self.isolatedDefaults())
        vm.mode = .password
        vm.length = 24
        vm.includeUppercase = true
        vm.minUppercase = 2
        vm.includeLowercase = true
        vm.minLowercase = 2
        vm.includeDigits = true
        vm.minDigits = 2
        vm.includeSymbols = true
        vm.minSymbols = 2
        vm.excludeAmbiguous = true

        vm.regenerate()
        #expect(vm.errorMessage == nil)
        #expect(vm.generatedValue.count == 24)
        #expect(vm.assessment != nil)
        #expect(!vm.generatedValue.contains("0"))
        #expect(!vm.generatedValue.contains("O"))
        #expect(!vm.generatedValue.contains("l"))
        #expect(!vm.generatedValue.contains("I"))

        vm.mode = .passphrase
        vm.wordCount = 5
        vm.separator = "."
        vm.capitalize = true
        vm.includeNumber = true

        vm.regenerate()
        #expect(vm.errorMessage == nil)
        let words = vm.generatedValue.split(separator: ".")
        #expect(words.count == 5)
        #expect(words.allSatisfy { $0.first?.isUppercase == true })
    }

    @Test
    @MainActor
    func displayValueBreaksBetweenCharactersAndCopyKeepsGeneratedValue() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }

        let vm = GeneratorViewModel(defaults: Self.isolatedDefaults())
        vm.mode = .password
        vm.length = 40
        vm.includeSymbols = true
        vm.minSymbols = 8
        vm.regenerate()
        #expect(vm.generatedValue.contains { "!@#$%^&*".contains($0) })
        #expect(vm.displayValue.contains("\u{200B}"))
        #expect(vm.displayValue.replacingOccurrences(of: "\u{200B}", with: "") == vm.generatedValue)

        vm.mode = .passphrase
        vm.separator = "-"
        vm.regenerate()
        #expect(vm.generatedValue.contains("-"))
        #expect(vm.displayValue.replacingOccurrences(of: "\u{200B}", with: "") == vm.generatedValue)

        vm.copy(using: harness.store)
        #expect(harness.pasteboard.string(forType: .string) == vm.generatedValue)
    }

    @Test
    @MainActor
    func copyGeneratedValueWritesConcealedPasteboard() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }

        let vm = GeneratorViewModel(defaults: Self.isolatedDefaults())
        vm.regenerate()
        vm.copy(using: harness.store)

        #expect(harness.pasteboard.string(forType: .string) == vm.generatedValue)
        #expect(Set(harness.pasteboard.types ?? []).contains(.concealed))
    }

    @Test
    @MainActor
    func generatorSurfacesErrorWhenAllCharacterClassesDisabled() {
        let vm = GeneratorViewModel(defaults: Self.isolatedDefaults())
        vm.mode = .password
        vm.includeUppercase = false
        vm.includeLowercase = false
        vm.includeDigits = false
        vm.includeSymbols = false

        vm.regenerate()
        #expect(vm.errorMessage != nil)
    }

    @Test
    @MainActor
    func minimumsNeverExceedLengthWhenRaisedAtEveryLength() {
        for length in GeneratorViewModel.lengthRange {
            let vm = GeneratorViewModel(defaults: Self.isolatedDefaults())
            vm.length = length
            for characterClass in GeneratorViewModel.CharacterClass.allCases {
                let upper = vm.minimumRange(for: characterClass).upperBound
                switch characterClass {
                case .uppercase: vm.minUppercase = upper
                case .lowercase: vm.minLowercase = upper
                case .digits: vm.minDigits = upper
                case .symbols: vm.minSymbols = upper
                }
                #expect(vm.minUppercase + vm.minLowercase + vm.minDigits + vm.minSymbols <= length)
                vm.regenerate()
                #expect(vm.errorMessage == nil)
            }
        }
    }

    @Test
    @MainActor
    func loweringLengthLowersMinimums() {
        let vm = GeneratorViewModel(defaults: Self.isolatedDefaults())
        vm.length = 64
        vm.minUppercase = 8
        vm.minLowercase = 8
        vm.minDigits = 8
        vm.minSymbols = 8
        vm.length = 8
        #expect(vm.minUppercase + vm.minLowercase + vm.minDigits + vm.minSymbols <= 8)
        vm.regenerate()
        #expect(vm.errorMessage == nil)
    }

    @Test
    @MainActor
    func enablingClassLowersMinimums() {
        let vm = GeneratorViewModel(defaults: Self.isolatedDefaults())
        vm.length = 8
        vm.includeSymbols = false
        vm.minUppercase = 3
        vm.minLowercase = 3
        vm.minDigits = 2
        vm.includeSymbols = true
        #expect(vm.minUppercase + vm.minLowercase + vm.minDigits + vm.minSymbols <= 8)
        vm.regenerate()
        #expect(vm.errorMessage == nil)
    }

    @Test
    @MainActor
    func minimumRangeReservesOtherEnabledMinimums() {
        let vm = GeneratorViewModel(defaults: Self.isolatedDefaults())
        vm.length = 10
        vm.includeSymbols = false
        vm.minUppercase = 2
        vm.minLowercase = 3
        vm.minDigits = 1
        #expect(vm.minimumRange(for: .digits) == 0...5)
        #expect(vm.minimumRange(for: .symbols) == 0...4)
    }
    static func isolatedDefaults() -> UserDefaults {
        let name = "GeneratorViewModelTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @MainActor
    private static func withSuite(_ body: (UserDefaults) throws -> Void) rethrows {
        let name = "GeneratorViewModelTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        try body(defaults)
    }

    @Test
    @MainActor
    func everyOptionChangedOnOneInstanceIsLoadedByTheNext() {
        Self.withSuite { defaults in
            let first = GeneratorViewModel(defaults: defaults)
            first.mode = .passphrase
            first.length = 40
            first.includeUppercase = false
            first.minUppercase = 0
            first.includeLowercase = true
            first.minLowercase = 3
            first.includeDigits = false
            first.minDigits = 2
            first.includeSymbols = false
            first.minSymbols = 4
            first.excludeAmbiguous = true
            first.wordCount = 9
            first.separator = "."
            first.capitalize = true
            first.includeNumber = true

            let second = GeneratorViewModel(defaults: defaults)
            #expect(second.mode == .passphrase)
            #expect(second.length == 40)
            #expect(second.includeUppercase == false)
            #expect(second.minUppercase == 0)
            #expect(second.includeLowercase == true)
            #expect(second.minLowercase == 3)
            #expect(second.includeDigits == false)
            #expect(second.minDigits == 2)
            #expect(second.includeSymbols == false)
            #expect(second.minSymbols == 4)
            #expect(second.excludeAmbiguous == true)
            #expect(second.wordCount == 9)
            #expect(second.separator == ".")
            #expect(second.capitalize == true)
            #expect(second.includeNumber == true)
        }
    }

    @Test
    @MainActor
    func minimumsLargerThanOneClassSurviveTheLoad() {
        Self.withSuite { defaults in
            let first = GeneratorViewModel(defaults: defaults)
            first.length = 8
            first.minUppercase = 0
            first.minLowercase = 0
            first.minDigits = 0
            first.minSymbols = 8

            let second = GeneratorViewModel(defaults: defaults)
            #expect(second.length == 8)
            #expect(second.minSymbols == 8)
            #expect(second.minUppercase == 0)
        }
    }

    @Test
    @MainActor
    func storedOutOfBoundsValuesLoadClamped() {
        Self.withSuite { defaults in
            defaults.set(5000, forKey: "generator.length")
            defaults.set(-4, forKey: "generator.minDigits")
            defaults.set(900, forKey: "generator.minSymbols")
            defaults.set(1, forKey: "generator.wordCount")
            let high = GeneratorViewModel(defaults: defaults)
            #expect(high.length == GeneratorViewModel.lengthRange.upperBound)
            #expect(high.minDigits == 0)
            #expect(high.minUppercase + high.minLowercase + high.minDigits + high.minSymbols <= high.length)
            #expect(high.wordCount == GeneratorViewModel.wordCountRange.lowerBound)
            #expect(high.errorMessage == nil)

            defaults.set(2, forKey: "generator.length")
            defaults.set(99, forKey: "generator.wordCount")
            let low = GeneratorViewModel(defaults: defaults)
            #expect(low.length == GeneratorViewModel.lengthRange.lowerBound)
            #expect(low.wordCount == GeneratorViewModel.wordCountRange.upperBound)
            #expect(low.errorMessage == nil)
        }
    }

    @Test
    @MainActor
    func nothingGeneratedIsWrittenToDefaults() {
        Self.withSuite { defaults in
            let suite = defaults.dictionaryRepresentation()
            let vm = GeneratorViewModel(defaults: defaults)
            vm.regenerate()
            vm.mode = .passphrase
            vm.regenerate()
            #expect(!vm.generatedValue.isEmpty)
            let keys = Set(defaults.dictionaryRepresentation().keys).subtracting(suite.keys)
            for key in keys where key.hasPrefix("generator.") {
                let value = defaults.object(forKey: key)
                #expect(value as? String != vm.generatedValue)
                #expect(!"\(value ?? "")".contains(vm.generatedValue))
            }
            #expect(!keys.contains("generator.generatedValue"))
            #expect(!keys.contains("generator.assessment"))
            #expect(!keys.contains("generator.errorMessage"))
        }
    }

    @Test
    @MainActor
    func liveInstancesDoNotWriteBackEachOthersStaleOptions() {
        Self.withSuite { defaults in
            let first = GeneratorViewModel(defaults: defaults)
            let second = GeneratorViewModel(defaults: defaults)
            first.length = 40
            second.excludeAmbiguous = true

            let third = GeneratorViewModel(defaults: defaults)
            #expect(third.length == 40)
            #expect(third.excludeAmbiguous == true)
        }
    }

    @Test
    @MainActor
    func liveInstancePicksUpOptionsAnotherInstanceStored() {
        Self.withSuite { defaults in
            let first = GeneratorViewModel(defaults: defaults)
            let second = GeneratorViewModel(defaults: defaults)
            first.length = 40
            first.mode = .passphrase
            first.separator = "."
            #expect(second.length == 40)
            #expect(second.mode == .passphrase)
            #expect(second.separator == ".")
            #expect(first.length == 40)
        }
    }

    @Test
    @MainActor
    func reloadingNeverWritesAndNeverTouchesGeneratedState() {
        Self.withSuite { defaults in
            let first = GeneratorViewModel(defaults: defaults)
            let second = GeneratorViewModel(defaults: defaults)
            first.length = 40
            defaults.set(5000, forKey: "generator.minDigits")
            first.excludeAmbiguous = true
            #expect(defaults.integer(forKey: "generator.minDigits") == 5000)
            #expect(second.minUppercase + second.minLowercase + second.minDigits + second.minSymbols <= second.length)
            #expect(second.errorMessage == nil)
            #expect(!second.generatedValue.isEmpty)
        }
    }

    @Test
    @MainActor
    func instancesOnOtherDefaultsAreUnaffected() {
        Self.withSuite { defaults in
            let other = Self.isolatedDefaults()
            let first = GeneratorViewModel(defaults: defaults)
            let second = GeneratorViewModel(defaults: other)
            first.length = 40
            #expect(second.length == 20)
            #expect(other.object(forKey: "generator.length") == nil)
        }
    }
}
