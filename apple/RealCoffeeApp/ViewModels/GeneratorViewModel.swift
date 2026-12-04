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

    var length: Int = 20
    var includeUppercase: Bool = true
    var minUppercase: Int = 1
    var includeLowercase: Bool = true
    var minLowercase: Int = 1
    var includeDigits: Bool = true
    var minDigits: Int = 1
    var includeSymbols: Bool = true
    var minSymbols: Int = 1
    var excludeAmbiguous: Bool = false

    var wordCount: Int = 6
    var separator: String = "-"
    var capitalize: Bool = false
    var includeNumber: Bool = false

    private(set) var generatedValue: String = ""
    private(set) var assessment: FfiPasswordAssessment?
    private(set) var errorMessage: String?

    init() {
        regenerate()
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

    func copy(using store: VaultStore) {
        guard !generatedValue.isEmpty else {
            return
        }
        _ = store.copySensitive(generatedValue)
    }
}
