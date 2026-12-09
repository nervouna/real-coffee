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

    var mode: Mode = .password { didSet { persist() } }

    enum CharacterClass: CaseIterable, Sendable {
        case uppercase
        case lowercase
        case digits
        case symbols
    }

    static let lengthRange = 8...128
    static let wordCountRange = 3...20

    var length: Int = 20 { didSet { optionsChanged() } }
    var includeUppercase: Bool = true { didSet { optionsChanged() } }
    var minUppercase: Int = 1 { didSet { optionsChanged() } }
    var includeLowercase: Bool = true { didSet { optionsChanged() } }
    var minLowercase: Int = 1 { didSet { optionsChanged() } }
    var includeDigits: Bool = true { didSet { optionsChanged() } }
    var minDigits: Int = 1 { didSet { optionsChanged() } }
    var includeSymbols: Bool = true { didSet { optionsChanged() } }
    var minSymbols: Int = 1 { didSet { optionsChanged() } }
    var excludeAmbiguous: Bool = false { didSet { persist() } }

    var wordCount: Int = 6 { didSet { persist() } }
    var separator: String = "-" { didSet { persist() } }
    var capitalize: Bool = false { didSet { persist() } }
    var includeNumber: Bool = false { didSet { persist() } }

    private(set) var generatedValue: String = ""
    private(set) var assessment: FfiPasswordAssessment?
    private(set) var errorMessage: String?

    @ObservationIgnored private var isNormalizing = false
    @ObservationIgnored private var isLoading = false

    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        load()
        regenerate()
    }

    private enum Key {
        static let mode = "generator.mode"
        static let length = "generator.length"
        static let includeUppercase = "generator.includeUppercase"
        static let minUppercase = "generator.minUppercase"
        static let includeLowercase = "generator.includeLowercase"
        static let minLowercase = "generator.minLowercase"
        static let includeDigits = "generator.includeDigits"
        static let minDigits = "generator.minDigits"
        static let includeSymbols = "generator.includeSymbols"
        static let minSymbols = "generator.minSymbols"
        static let excludeAmbiguous = "generator.excludeAmbiguous"
        static let wordCount = "generator.wordCount"
        static let separator = "generator.separator"
        static let capitalize = "generator.capitalize"
        static let includeNumber = "generator.includeNumber"
    }

    private func storedInt(_ key: String) -> Int? {
        (defaults.object(forKey: key) as? NSNumber)?.intValue
    }

    private func storedBool(_ key: String) -> Bool? {
        defaults.object(forKey: key) as? Bool
    }

    private func load() {
        isLoading = true
        isNormalizing = true
        defer { isLoading = false }
        if let raw = defaults.string(forKey: Key.mode), let stored = Mode(rawValue: raw) {
            mode = stored
        }
        length = storedInt(Key.length) ?? length
        includeUppercase = storedBool(Key.includeUppercase) ?? includeUppercase
        minUppercase = storedInt(Key.minUppercase) ?? minUppercase
        includeLowercase = storedBool(Key.includeLowercase) ?? includeLowercase
        minLowercase = storedInt(Key.minLowercase) ?? minLowercase
        includeDigits = storedBool(Key.includeDigits) ?? includeDigits
        minDigits = storedInt(Key.minDigits) ?? minDigits
        includeSymbols = storedBool(Key.includeSymbols) ?? includeSymbols
        minSymbols = storedInt(Key.minSymbols) ?? minSymbols
        excludeAmbiguous = storedBool(Key.excludeAmbiguous) ?? excludeAmbiguous
        wordCount = min(
            max(storedInt(Key.wordCount) ?? wordCount, Self.wordCountRange.lowerBound),
            Self.wordCountRange.upperBound
        )
        separator = defaults.string(forKey: Key.separator) ?? separator
        capitalize = storedBool(Key.capitalize) ?? capitalize
        includeNumber = storedBool(Key.includeNumber) ?? includeNumber
        isNormalizing = false
        normalizeMinimums()
    }

    private func persist() {
        guard !isLoading else {
            return
        }
        defaults.set(mode.rawValue, forKey: Key.mode)
        defaults.set(length, forKey: Key.length)
        defaults.set(includeUppercase, forKey: Key.includeUppercase)
        defaults.set(minUppercase, forKey: Key.minUppercase)
        defaults.set(includeLowercase, forKey: Key.includeLowercase)
        defaults.set(minLowercase, forKey: Key.minLowercase)
        defaults.set(includeDigits, forKey: Key.includeDigits)
        defaults.set(minDigits, forKey: Key.minDigits)
        defaults.set(includeSymbols, forKey: Key.includeSymbols)
        defaults.set(minSymbols, forKey: Key.minSymbols)
        defaults.set(excludeAmbiguous, forKey: Key.excludeAmbiguous)
        defaults.set(wordCount, forKey: Key.wordCount)
        defaults.set(separator, forKey: Key.separator)
        defaults.set(capitalize, forKey: Key.capitalize)
        defaults.set(includeNumber, forKey: Key.includeNumber)
    }

    private func optionsChanged() {
        normalizeMinimums()
        persist()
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
