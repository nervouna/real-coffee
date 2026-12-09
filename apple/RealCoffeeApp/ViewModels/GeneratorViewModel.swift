import Foundation
import Observation
import RealCoffeeKit

@MainActor
@Observable
final class GeneratorViewModel {
    enum Mode: String, CaseIterable, Sendable, Identifiable {
        case password
        case passphrase

        var id: Self { self }

        var title: String {
            switch self {
            case .password: return "Password"
            case .passphrase: return "Passphrase"
            }
        }
    }

    var mode: Mode = .password

    enum CharacterClass: CaseIterable, Sendable {
        case uppercase
        case lowercase
        case digits
        case symbols
    }

    static let lengthRange = 8...128
    static let wordCountRange = 3...20

    var length: Int = 20 { didSet { normalizeMinimums() } }
    var includeUppercase: Bool = true { didSet { normalizeMinimums() } }
    var minUppercase: Int = 1 { didSet { normalizeMinimums() } }
    var includeLowercase: Bool = true { didSet { normalizeMinimums() } }
    var minLowercase: Int = 1 { didSet { normalizeMinimums() } }
    var includeDigits: Bool = true { didSet { normalizeMinimums() } }
    var minDigits: Int = 1 { didSet { normalizeMinimums() } }
    var includeSymbols: Bool = true { didSet { normalizeMinimums() } }
    var minSymbols: Int = 1 { didSet { normalizeMinimums() } }
    var excludeAmbiguous: Bool = false

    var wordCount: Int = 6
    var separator: String = "-"
    var capitalize: Bool = false
    var includeNumber: Bool = false

    private(set) var generatedValue: String = ""
    private(set) var assessment: FfiPasswordAssessment?
    private(set) var errorMessage: String?

    @ObservationIgnored private var isNormalizing = false

    init() {
        regenerate()
    }

    func minimumRange(for characterClass: CharacterClass) -> ClosedRange<Int> {
        let others = CharacterClass.allCases
            .filter { $0 != characterClass }
            .reduce(0) { $0 + effectiveMinimum(for: $1) }
        return 0...max(0, length - others)
    }

    private func isIncluded(_ characterClass: CharacterClass) -> Bool {
        switch characterClass {
        case .uppercase: return includeUppercase
        case .lowercase: return includeLowercase
        case .digits: return includeDigits
        case .symbols: return includeSymbols
        }
    }

    private func minimum(for characterClass: CharacterClass) -> Int {
        switch characterClass {
        case .uppercase: return minUppercase
        case .lowercase: return minLowercase
        case .digits: return minDigits
        case .symbols: return minSymbols
        }
    }

    private func setMinimum(_ value: Int, for characterClass: CharacterClass) {
        switch characterClass {
        case .uppercase: minUppercase = value
        case .lowercase: minLowercase = value
        case .digits: minDigits = value
        case .symbols: minSymbols = value
        }
    }

    private func effectiveMinimum(for characterClass: CharacterClass) -> Int {
        isIncluded(characterClass) ? max(0, minimum(for: characterClass)) : 0
    }

    private func normalizeMinimums() {
        guard !isNormalizing else {
            return
        }
        isNormalizing = true
        defer { isNormalizing = false }
        if !Self.lengthRange.contains(length) {
            length = min(max(length, Self.lengthRange.lowerBound), Self.lengthRange.upperBound)
        }
        for characterClass in CharacterClass.allCases where minimum(for: characterClass) < 0 {
            setMinimum(0, for: characterClass)
        }
        var excess = CharacterClass.allCases.reduce(0) { $0 + effectiveMinimum(for: $1) } - length
        for characterClass in CharacterClass.allCases.reversed() where excess > 0 && isIncluded(characterClass) {
            let current = minimum(for: characterClass)
            let lowered = min(current, excess)
            setMinimum(current - lowered, for: characterClass)
            excess -= lowered
        }
    }

    func passwordOptions() -> FfiPasswordOptions {
        FfiPasswordOptions(
            length: UInt32(max(1, length)),
            uppercase: includeUppercase ? .atLeast(UInt32(max(0, minUppercase))) : .disabled,
            lowercase: includeLowercase ? .atLeast(UInt32(max(0, minLowercase))) : .disabled,
            digits: includeDigits ? .atLeast(UInt32(max(0, minDigits))) : .disabled,
            symbols: includeSymbols ? .atLeast(UInt32(max(0, minSymbols))) : .disabled,
            excludeAmbiguous: excludeAmbiguous
        )
    }

    func passphraseOptions() -> FfiPassphraseOptions {
        FfiPassphraseOptions(
            wordCount: UInt32(max(1, wordCount)),
            separator: separator,
            capitalize: capitalize,
            includeNumber: includeNumber
        )
    }

    func regenerate() {
        errorMessage = nil
        do {
            switch mode {
            case .password:
                generatedValue = try RealCoffeeCore.generatePassword(passwordOptions())
            case .passphrase:
                generatedValue = try RealCoffeeCore.generatePassphrase(passphraseOptions())
            }
            assessment = RealCoffeeCore.assessPassword(generatedValue)
        } catch {
            errorMessage = AuthViewModel.describeError(error)
        }
    }

    var displayValue: String {
        generatedValue.map(String.init).joined(separator: "\u{200B}")
    }

    func copy(using store: VaultStore) {
        guard !generatedValue.isEmpty else {
            return
        }
        _ = store.copySensitive(generatedValue)
    }
}
