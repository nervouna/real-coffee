import Foundation

public extension FfiCharClassRule {
    static let optional = FfiCharClassRule(enabled: true, minCount: 0)
    static let disabled = FfiCharClassRule(enabled: false, minCount: 0)

    static func atLeast(_ count: UInt32) -> FfiCharClassRule {
        FfiCharClassRule(enabled: true, minCount: count)
    }
}

public extension FfiPasswordOptions {
    static let standard = FfiPasswordOptions(
        length: 20,
        uppercase: .optional,
        lowercase: .optional,
        digits: .optional,
        symbols: .optional,
        excludeAmbiguous: false
    )
}

public extension FfiPassphraseOptions {
    static let standard = FfiPassphraseOptions(
        wordCount: 6,
        separator: "-",
        capitalize: false,
        includeNumber: false
    )
}

public enum RealCoffeeCore {
    public static func coreVersion() -> String {
        RealCoffeeKit.coreVersion()
    }

    public static func generatePassword(_ options: FfiPasswordOptions = .standard) throws -> String {
        try RealCoffeeKit.generatePassword(options: options)
    }

    public static func generatePassphrase(_ options: FfiPassphraseOptions = .standard) throws -> String {
        try RealCoffeeKit.generatePassphrase(options: options)
    }

    public static func generateTotp(secret: String, timestampSecs: UInt64) throws -> FfiTotpCode {
        try RealCoffeeKit.generateTotp(rawSecret: secret, timestampSecs: timestampSecs)
    }

    public static func generateTotpNow(secret: String) throws -> FfiTotpCode {
        try RealCoffeeKit.generateTotpNow(rawSecret: secret)
    }

    public static func searchItems(
        _ items: [FfiVaultItem],
        query: String,
        contextUri: String? = nil,
        frecency: [String: FfiFrecencyEntry] = [:]
    ) -> [FfiSearchHit] {
        RealCoffeeKit.searchItems(
            items: items,
            query: query,
            contextUri: contextUri,
            frecency: frecency
        )
    }

    public static func searchItemsWithOptions(
        _ items: [FfiVaultItem],
        options: FfiSearchOptions
    ) -> [FfiSearchHit] {
        RealCoffeeKit.searchItemsWithOptions(items: items, options: options)
    }

    public static func matchingItems(_ items: [FfiVaultItem], targetUri: String) -> [FfiVaultItem] {
        RealCoffeeKit.matchingItems(items: items, targetUri: targetUri)
    }

    public static func matchingItemsWithMode(
        _ items: [FfiVaultItem],
        targetUri: String,
        defaultMode: FfiUriMatchMode = .baseDomain
    ) -> [FfiVaultItem] {
        RealCoffeeKit.matchingItemsWithMode(
            items: items,
            targetUri: targetUri,
            defaultMode: defaultMode
        )
    }

    public static func urisMatch(
        storedUri: String,
        targetUri: String,
        mode: FfiUriMatchMode = .baseDomain
    ) -> Bool {
        RealCoffeeKit.urisMatch(storedUri: storedUri, targetUri: targetUri, mode: mode)
    }

    public static func assessPassword(_ password: String) -> FfiPasswordAssessment {
        RealCoffeeKit.assessPassword(password: password)
    }

    public static func isApiKeyNote(_ item: FfiVaultItem) -> Bool {
        RealCoffeeKit.isApiKeyNote(item: item)
    }

    public static func extractApiKeyNote(_ item: FfiVaultItem) -> FfiApiKeyNote? {
        RealCoffeeKit.extractApiKeyNote(item: item)
    }

    public static func buildApiKeyItem(_ spec: NewFfiApiKeyNote) throws -> NewFfiVaultItem {
        try RealCoffeeKit.buildApiKeyItem(spec: spec)
    }

    public static func analyzeVault(_ items: [FfiVaultItem]) -> FfiWatchtowerReport {
        RealCoffeeKit.analyzeVault(items: items)
    }

    public static func findMatchingPasskeys(
        _ items: [FfiVaultItem],
        rpId: String,
        allowCredentialIds: [Data] = []
    ) throws -> [FfiVaultPasskeyEntry] {
        try RealCoffeeKit.findMatchingPasskeys(
            items: items,
            rpId: rpId,
            allowCredentialIds: allowCredentialIds
        )
    }

    public static func createPasskeyCredential(
        _ request: FfiCreatePasskeyRequest
    ) throws -> FfiCreatePasskeyResult {
        try RealCoffeeKit.createPasskeyCredential(request: request)
    }

    public static func assertPasskeyCredential(
        _ credential: FfiVaultFido2Credential,
        request: FfiAssertPasskeyRequest
    ) throws -> FfiAssertPasskeyResult {
        try RealCoffeeKit.assertPasskeyCredential(credential: credential, request: request)
    }

    public static func verifyPasskeySignature(
        publicKeyCose: Data,
        authenticatorData: Data,
        clientDataJson: Data,
        signature: Data
    ) throws {
        try RealCoffeeKit.verifyPasskeySignature(
            publicKeyCose: publicKeyCose,
            authenticatorData: authenticatorData,
            clientDataJson: clientDataJson,
            signature: signature
        )
    }

    public static func openEngine(
        dbPath: String,
        baseUrl: String,
        deviceId: String,
        deviceName: String
    ) throws -> FfiVaultEngine {
        try newEngine(
            dbPath: dbPath,
            baseUrl: baseUrl,
            deviceId: deviceId,
            deviceName: deviceName
        )
    }
}
