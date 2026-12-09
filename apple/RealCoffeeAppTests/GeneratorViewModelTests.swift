import Foundation
import RealCoffeeKit
import Testing
@testable import RealCoffee

@Suite
struct GeneratorViewModelTests {
    @Test
    @MainActor
    func generatorProducesValidPasswordsPassphrasesAndAssessment() throws {
        let vm = GeneratorViewModel()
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

        let vm = GeneratorViewModel()
        vm.mode = .password
        vm.length = 40
        vm.includeSymbols = true
        vm.minSymbols = 8
        vm.regenerate()
        #expect(vm.generatedValue.contains("!") || vm.generatedValue.contains("@"))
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

        let vm = GeneratorViewModel()
        vm.regenerate()
        vm.copy(using: harness.store)

        #expect(harness.pasteboard.string(forType: .string) == vm.generatedValue)
        #expect(Set(harness.pasteboard.types ?? []).contains(.concealed))
    }

    @Test
    @MainActor
    func generatorSurfacesErrorWhenAllCharacterClassesDisabled() {
        let vm = GeneratorViewModel()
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
            let vm = GeneratorViewModel()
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
        let vm = GeneratorViewModel()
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
        let vm = GeneratorViewModel()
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
        let vm = GeneratorViewModel()
        vm.length = 10
        vm.includeSymbols = false
        vm.minUppercase = 2
        vm.minLowercase = 3
        vm.minDigits = 1
        #expect(vm.minimumRange(for: .digits) == 0...5)
        #expect(vm.minimumRange(for: .symbols) == 0...4)
    }
}
