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
}
