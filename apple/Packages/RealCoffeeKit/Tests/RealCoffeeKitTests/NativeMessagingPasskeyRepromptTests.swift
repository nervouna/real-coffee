import Foundation
import Testing
@testable import RealCoffeeKit

@MainActor
final class PasskeyRepromptHost {
    static let rpId = "example.com"

    let host: RepromptHost
    let repromptPasskey: NativePasskeyCreateResult
    let plainPasskey: NativePasskeyCreateResult

    init(allowDevicePasscodeFallback: Bool = false) async throws {
        host = try await RepromptHost()
        host.store.allowDevicePasscodeFallback = allowDevicePasscodeFallback
        await host.store.settleBiometricKeyOperations()
        let (reprompt, _) = try await host.call("passkey_create", Self.createParams(userHandle: "dXNlci1oYW5kbGUtMQ"))
        repromptPasskey = try reprompt.decodeResult(NativePasskeyCreateResult.self)
        let (plain, _) = try await host.call("passkey_create", Self.createParams(userHandle: "dXNlci1oYW5kbGUtMg"))
        plainPasskey = try plain.decodeResult(NativePasskeyCreateResult.self)
        try await setReprompt(true, on: repromptPasskey.itemId)
    }

    func tearDown() {
        host.tearDown()
    }

    var engine: MockVaultEngine { host.engine }
    var store: VaultStore { host.store }
    var biometrics: MockBiometricAuthenticator { host.biometrics }
    var keychainBackend: MockKeychainBackend { host.keychainBackend }

    func setReprompt(_ reprompt: Bool, on itemId: String) async throws {
        let index = try #require(engine.storedItems.firstIndex { $0.id == itemId })
        engine.storedItems[index].reprompt = reprompt ? 1 : nil
        _ = try await store.sync()
    }

    func counter(_ itemId: String) -> String? {
        engine.storedItems.first { $0.id == itemId }?.login?.fido2Credentials.first?.counter
    }

    static func createParams(userHandle: String) -> [String: JSONValue] {
        [
            "rpId": .string(rpId),
            "userHandle": .string(userHandle),
            "userName": .string("alice@example.com"),
            "challenge": .string("cmVnLWNoYWxsZW5nZS0x"),
            "origin": .string("https://example.com"),
        ]
    }

    func assertParams(
        _ passkey: NativePasskeyCreateResult,
        withItemId: Bool = true,
        _ overrides: [String: JSONValue] = [:]
    ) -> [String: JSONValue] {
        var params: [String: JSONValue] = [
            "credentialId": .string(passkey.rawId),
            "rpId": .string(Self.rpId),
            "challenge": .string("YXNzZXJ0LWNoYWxsZW5nZS0x"),
            "origin": .string("https://example.com"),
        ]
        if withItemId {
            params["itemId"] = .string(passkey.itemId)
        }
        params.merge(overrides) { _, new in new }
        return params
    }

    func assert(
        _ passkey: NativePasskeyCreateResult,
        withItemId: Bool = true,
        _ overrides: [String: JSONValue] = [:]
    ) async throws -> (response: NativeMessagingResponse, wire: String) {
        try await host.call("passkey_assert", assertParams(passkey, withItemId: withItemId, overrides))
    }

    func list(_ overrides: [String: JSONValue] = [:]) async throws -> (response: NativeMessagingResponse, wire: String) {
        var params: [String: JSONValue] = ["rpId": .string(Self.rpId)]
        params.merge(overrides) { _, new in new }
        return try await host.call("passkey_list", params)
    }
}

private struct SigningSnapshot {
    let assertCalls: Int
    let counter: String?
    let verifierReads: Int
    let userVerifications: Int

    @MainActor
    init(_ fixture: PasskeyRepromptHost) {
        assertCalls = fixture.engine.assertPasskeyCallCount
        counter = fixture.counter(fixture.repromptPasskey.itemId)
        verifierReads = fixture.keychainBackend.biometryOnlyLoadReasons.count
        userVerifications = fixture.biometrics.authenticateCallCount
    }
}

private func listedPasskeys(_ response: NativeMessagingResponse) -> [[String: JSONValue]] {
    guard case .object(let result) = response.result, case .array(let passkeys) = result["passkeys"] else {
        return []
    }
    return passkeys.compactMap { entry in
        if case .object(let object) = entry {
            return object
        }
        return nil
    }
}

@Suite
struct NativeMessagingPasskeyRepromptTests {
    private let userVerifiedFlag: UInt8 = 0x04
    private let biometricReprompt: [String: JSONValue] = ["biometricReprompt": .bool(true)]

    @MainActor
    private func masterPassword(_ password: String = RepromptHost.masterPassword) -> [String: JSONValue] {
        ["masterPassword": .string(password)]
    }

    @MainActor
    private func expectNothingSigned(
        _ fixture: PasskeyRepromptHost,
        since before: SigningSnapshot,
        _ response: NativeMessagingResponse,
        _ wire: String
    ) {
        #expect(!response.ok)
        #expect(!wire.contains("signature"))
        #expect(fixture.engine.assertPasskeyCallCount == before.assertCalls)
        #expect(fixture.counter(fixture.repromptPasskey.itemId) == before.counter)
        #expect(fixture.store.frecency[fixture.repromptPasskey.itemId] == nil)
        #expect(fixture.host.leakedSecrets(wire).isEmpty)
    }

    @Test
    @MainActor
    func passkeyListDisclosesRepromptEntriesOnlyWhenAskedTo() async throws {
        let fixture = try await PasskeyRepromptHost()
        defer { fixture.tearDown() }

        for overrides: [String: JSONValue] in [[:], ["includeReprompt": .bool(false)]] {
            let (response, wire) = try await fixture.list(overrides)
            #expect(response.ok)
            let passkeys = listedPasskeys(response)
            #expect(passkeys.map { $0["itemId"] } == [.string(fixture.plainPasskey.itemId)])
            #expect(passkeys.map { $0["requiresReprompt"] } == [.bool(false)])
            #expect(fixture.host.leakedSecrets(wire).isEmpty)
        }

        let (response, wire) = try await fixture.list(["includeReprompt": .bool(true)])
        #expect(response.ok)
        #expect(fixture.host.leakedSecrets(wire).isEmpty)
        let byItem = Dictionary(uniqueKeysWithValues: listedPasskeys(response).compactMap { entry -> (String, [String: JSONValue])? in
            guard case .string(let itemId) = entry["itemId"] else {
                return nil
            }
            return (itemId, entry)
        })
        #expect(byItem.count == 2)
        #expect(byItem[fixture.repromptPasskey.itemId]?["requiresReprompt"] == .bool(true))
        #expect(byItem[fixture.repromptPasskey.itemId]?["credentialId"] == .string(fixture.repromptPasskey.rawId))
        #expect(byItem[fixture.plainPasskey.itemId]?["requiresReprompt"] == .bool(false))
        #expect(fixture.keychainBackend.biometryOnlyLoadReasons.isEmpty)
    }

    @Test(arguments: [true, false])
    @MainActor
    func biometricRepromptSignsTheRepromptItemAfterOneVerifierCheckInsteadOfUserVerification(withItemId: Bool) async throws {
        let fixture = try await PasskeyRepromptHost()
        defer { fixture.tearDown() }
        #expect(fixture.store.canVerifyWithBiometrics)
        let before = SigningSnapshot(fixture)

        let (response, wire) = try await fixture.assert(
            fixture.repromptPasskey,
            withItemId: withItemId,
            biometricReprompt.merging(["requireUserVerification": .bool(true)]) { _, new in new }
        )

        #expect(response.ok)
        #expect(fixture.host.leakedSecrets(wire).isEmpty)
        let result = try response.decodeResult(NativePasskeyAssertResult.self)
        #expect(result.itemId == fixture.repromptPasskey.itemId)
        #expect(try repromptAuthenticatorFlags(result.authenticatorData) & userVerifiedFlag != 0)
        #expect(fixture.keychainBackend.biometryOnlyLoadReasons.count == before.verifierReads + 1)
        #expect(fixture.keychainBackend.biometryOnlyLoadReasons.last?.contains(PasskeyRepromptHost.rpId) == true)
        #expect(fixture.keychainBackend.authenticatedLoadReasons.isEmpty)
        #expect(fixture.biometrics.authenticateCallCount == before.userVerifications)
        #expect(fixture.engine.assertPasskeyCallCount == before.assertCalls + 1)
        #expect(fixture.store.frecency[fixture.repromptPasskey.itemId] != nil)
    }

    @Test
    @MainActor
    func theVerifierCountsAsUserVerificationWhateverThePreference() async throws {
        let fixture = try await PasskeyRepromptHost()
        defer { fixture.tearDown() }

        let (response, _) = try await fixture.assert(
            fixture.repromptPasskey,
            biometricReprompt.merging(["userVerification": .string("discouraged")]) { _, new in new }
        )

        #expect(response.ok)
        let result = try response.decodeResult(NativePasskeyAssertResult.self)
        #expect(try repromptAuthenticatorFlags(result.authenticatorData) & userVerifiedFlag != 0)
        #expect(fixture.keychainBackend.biometryOnlyLoadReasons.count == 1)
        #expect(fixture.biometrics.authenticateCallCount == 0)
    }

    @Test(arguments: [nil, false] as [Bool?])
    @MainActor
    func withoutTheFlagARepromptItemIsRefusedAndTheVerifierNeverRuns(flag: Bool?) async throws {
        let fixture = try await PasskeyRepromptHost()
        defer { fixture.tearDown() }
        let before = SigningSnapshot(fixture)
        var overrides: [String: JSONValue] = ["requireUserVerification": .bool(true)]
        if let flag {
            overrides["biometricReprompt"] = .bool(flag)
        }

        for withItemId in [true, false] {
            let (response, wire) = try await fixture.assert(fixture.repromptPasskey, withItemId: withItemId, overrides)
            #expect(response.error?.code.rawValue == "repromptRequired")
            expectNothingSigned(fixture, since: before, response, wire)
        }
        #expect(fixture.keychainBackend.biometryOnlyLoadReasons.count == before.verifierReads)
        #expect(fixture.biometrics.authenticateCallCount == before.userVerifications)
    }

    @Test
    @MainActor
    func theFlagLeavesANonRepromptItemOnTheUserVerificationPath() async throws {
        let fixture = try await PasskeyRepromptHost()
        defer { fixture.tearDown() }

        let (response, _) = try await fixture.assert(
            fixture.plainPasskey,
            biometricReprompt.merging(["requireUserVerification": .bool(true)]) { _, new in new }
        )

        #expect(response.ok)
        #expect(fixture.biometrics.authenticateCallCount == 1)
        #expect(fixture.keychainBackend.biometryOnlyLoadReasons.isEmpty)
    }

    @Test
    @MainActor
    func anUnavailableVerifierRefusesWithoutPrompting() async throws {
        let fixture = try await PasskeyRepromptHost()
        defer { fixture.tearDown() }
        fixture.biometrics.available = false
        #expect(!fixture.store.canVerifyWithBiometrics)
        let before = SigningSnapshot(fixture)

        let (response, wire) = try await fixture.assert(fixture.repromptPasskey, biometricReprompt)

        #expect(response.error?.code == .biometricsUnavailable)
        expectNothingSigned(fixture, since: before, response, wire)
        #expect(fixture.keychainBackend.biometryOnlyLoadReasons.count == before.verifierReads)
        #expect(fixture.biometrics.authenticateCallCount == before.userVerifications)
    }

    @Test
    @MainActor
    func disabledBiometricUnlockRefusesWithoutPrompting() async throws {
        let fixture = try await PasskeyRepromptHost()
        defer { fixture.tearDown() }
        fixture.store.isBiometricUnlockEnabled = false
        await fixture.store.settleBiometricKeyOperations()
        let before = SigningSnapshot(fixture)

        let (response, wire) = try await fixture.assert(fixture.repromptPasskey, biometricReprompt)

        #expect(response.error?.code == .biometricsUnavailable)
        expectNothingSigned(fixture, since: before, response, wire)
        #expect(fixture.keychainBackend.biometryOnlyLoadReasons.count == before.verifierReads)
    }

    @Test(arguments: [BiometricAuthError.cancelled, .userFallback, .failed("Not recognized")])
    @MainActor
    func anAbandonedOrFailedVerifierRefuses(_ failure: BiometricAuthError) async throws {
        let fixture = try await PasskeyRepromptHost()
        defer { fixture.tearDown() }
        fixture.biometrics.nextResult = .failure(failure)
        let before = SigningSnapshot(fixture)

        let (response, wire) = try await fixture.assert(fixture.repromptPasskey, biometricReprompt)

        #expect(response.error?.code.rawValue == "repromptRequired")
        expectNothingSigned(fixture, since: before, response, wire)
        #expect(fixture.keychainBackend.biometryOnlyLoadReasons.count == before.verifierReads + 1)
        #expect(fixture.biometrics.authenticateCallCount == before.userVerifications)
    }

    @Test
    @MainActor
    func anUnavailableCheckAnswersBiometricsUnavailable() async throws {
        let fixture = try await PasskeyRepromptHost()
        defer { fixture.tearDown() }
        fixture.biometrics.nextResult = .failure(.unavailable("Lockout"))
        let before = SigningSnapshot(fixture)

        let (response, wire) = try await fixture.assert(fixture.repromptPasskey, biometricReprompt)

        #expect(response.error?.code == .biometricsUnavailable)
        expectNothingSigned(fixture, since: before, response, wire)
        #expect(fixture.keychainBackend.biometryOnlyLoadReasons.count == before.verifierReads + 1)
        #expect(fixture.biometrics.authenticateCallCount == before.userVerifications)
    }

    @Test
    @MainActor
    func aStoredKeyThatDoesNotMatchTheSessionRefuses() async throws {
        let fixture = try await PasskeyRepromptHost()
        defer { fixture.tearDown() }
        try fixture.store.keychainStore.saveUserKey(Data(repeating: 0x55, count: 64))
        let before = SigningSnapshot(fixture)

        let (response, wire) = try await fixture.assert(fixture.repromptPasskey, biometricReprompt)

        #expect(response.error?.code.rawValue == "repromptRequired")
        expectNothingSigned(fixture, since: before, response, wire)
        #expect(fixture.keychainBackend.biometryOnlyLoadReasons.count == before.verifierReads + 1)
        #expect(fixture.biometrics.authenticateCallCount == before.userVerifications)
    }

    @Test(arguments: [false, true])
    @MainActor
    func aLockDuringTheVerifierSignsNothing(unlockAgain: Bool) async throws {
        let fixture = try await PasskeyRepromptHost()
        defer { fixture.tearDown() }
        let before = SigningSnapshot(fixture)
        let gate = OneShotGate()
        fixture.keychainBackend.biometryOnlyGate = { gate.pass() }

        let pending = Task { @MainActor in
            try await fixture.assert(fixture.repromptPasskey, biometricReprompt)
        }
        try await gate.waitUntilEntered()
        try await fixture.store.lock()
        if unlockAgain {
            try await fixture.store.unlockWithPassword(RepromptHost.masterPassword)
            await fixture.store.settleBiometricKeyOperations()
        }
        gate.open()

        let (response, wire) = try await pending.value
        #expect(response.error?.code == .locked)
        expectNothingSigned(fixture, since: before, response, wire)
        #expect(fixture.store.status == (unlockAgain ? .unlocked : .locked))
    }

    @Test
    @MainActor
    func aRequestCancelledDuringTheVerifierSignsNothing() async throws {
        let fixture = try await PasskeyRepromptHost()
        defer { fixture.tearDown() }
        let before = SigningSnapshot(fixture)
        let gate = OneShotGate()
        fixture.keychainBackend.biometryOnlyGate = { gate.pass() }

        let pending = Task { @MainActor in
            try await fixture.assert(fixture.repromptPasskey, biometricReprompt)
        }
        try await gate.waitUntilEntered()
        pending.cancel()
        gate.open()

        let (response, wire) = try await pending.value
        #expect(response.error?.code == .locked)
        expectNothingSigned(fixture, since: before, response, wire)
    }

    @Test
    @MainActor
    func anItemTrashedDuringTheVerifierIsNotSigned() async throws {
        let fixture = try await PasskeyRepromptHost()
        defer { fixture.tearDown() }
        let before = SigningSnapshot(fixture)
        let gate = OneShotGate()
        fixture.keychainBackend.biometryOnlyGate = { gate.pass() }

        let pending = Task { @MainActor in
            try await fixture.assert(fixture.repromptPasskey, biometricReprompt)
        }
        try await gate.waitUntilEntered()
        try await fixture.store.softDeleteItem(id: fixture.repromptPasskey.itemId)
        gate.open()

        let (response, wire) = try await pending.value
        expectNothingSigned(fixture, since: before, response, wire)
    }

    @Test(arguments: [false, true])
    @MainActor
    func aPassingUserVerificationNeverClearsARepromptItem(allowDevicePasscodeFallback: Bool) async throws {
        let fixture = try await PasskeyRepromptHost(allowDevicePasscodeFallback: allowDevicePasscodeFallback)
        defer { fixture.tearDown() }
        try await fixture.store.lock()
        try await fixture.store.unlockWithBiometrics()
        #expect(fixture.store.status == .unlocked)
        let before = SigningSnapshot(fixture)

        for preference in ["required", "preferred"] {
            let (response, wire) = try await fixture.assert(
                fixture.repromptPasskey,
                ["userVerification": .string(preference)]
            )
            #expect(response.error?.code.rawValue == "repromptRequired")
            expectNothingSigned(fixture, since: before, response, wire)
        }
        #expect(fixture.keychainBackend.biometryOnlyLoadReasons.count == before.verifierReads)
    }

    @Test(arguments: [false, true], [false, true])
    @MainActor
    func anItemThatTurnsRepromptDuringUserVerificationIsNotSigned(
        flagged: Bool,
        allowDevicePasscodeFallback: Bool
    ) async throws {
        let fixture = try await PasskeyRepromptHost(allowDevicePasscodeFallback: allowDevicePasscodeFallback)
        defer { fixture.tearDown() }
        let plainId = fixture.plainPasskey.itemId
        let counterBefore = fixture.counter(plainId)
        let assertCallsBefore = fixture.engine.assertPasskeyCallCount
        let verifierReadsBefore = fixture.keychainBackend.biometryOnlyLoadReasons.count
        let userVerification = AsyncGate()
        fixture.biometrics.authenticateGate = { await userVerification.wait() }
        var overrides: [String: JSONValue] = ["requireUserVerification": .bool(true)]
        if flagged {
            overrides["biometricReprompt"] = .bool(true)
        }

        let pending = Task { @MainActor in
            try await fixture.assert(fixture.plainPasskey, overrides)
        }
        _ = try await eventually { userVerification.waitingCount > 0 ? true : nil }
        try await fixture.setReprompt(true, on: plainId)
        userVerification.open()

        let (response, wire) = try await pending.value
        #expect(response.error?.code.rawValue == "repromptRequired")
        #expect(!wire.contains("signature"))
        #expect(fixture.engine.assertPasskeyCallCount == assertCallsBefore)
        #expect(fixture.counter(plainId) == counterBefore)
        #expect(fixture.store.frecency[plainId] == nil)
        #expect(fixture.keychainBackend.biometryOnlyLoadReasons.count == verifierReadsBefore)
    }

    @Test
    @MainActor
    func eachRequestRunsItsOwnCheck() async throws {
        let fixture = try await PasskeyRepromptHost()
        defer { fixture.tearDown() }

        let (first, _) = try await fixture.assert(fixture.repromptPasskey, biometricReprompt)
        #expect(first.ok)
        let afterFirst = SigningSnapshot(fixture)

        fixture.biometrics.nextResult = .failure(.cancelled)
        let (second, secondWire) = try await fixture.assert(fixture.repromptPasskey, biometricReprompt)
        #expect(second.error?.code.rawValue == "repromptRequired")
        #expect(!secondWire.contains("signature"))
        #expect(fixture.engine.assertPasskeyCallCount == afterFirst.assertCalls)
        #expect(fixture.counter(fixture.repromptPasskey.itemId) == afterFirst.counter)

        let (unflagged, _) = try await fixture.assert(fixture.repromptPasskey)
        #expect(unflagged.error?.code.rawValue == "repromptRequired")

        fixture.biometrics.nextResult = .success(())
        let (third, _) = try await fixture.assert(fixture.repromptPasskey, biometricReprompt)
        #expect(third.ok)
        #expect(fixture.keychainBackend.biometryOnlyLoadReasons.count == afterFirst.verifierReads + 2)
        #expect(fixture.biometrics.authenticateCallCount == 0)
    }

    @Test(arguments: [true, false])
    @MainActor
    func aVerifiedMasterPasswordSignsTheRepromptItemWithoutTouchId(withItemId: Bool) async throws {
        let fixture = try await PasskeyRepromptHost()
        defer { fixture.tearDown() }
        fixture.biometrics.available = false
        #expect(!fixture.store.canVerifyWithBiometrics)
        let before = SigningSnapshot(fixture)
        let verificationsBefore = fixture.engine.verifyMasterPasswordCallCount

        let (response, wire) = try await fixture.assert(
            fixture.repromptPasskey,
            withItemId: withItemId,
            masterPassword().merging(["userVerification": .string("discouraged")]) { _, new in new }
        )

        #expect(response.ok)
        #expect(fixture.host.leakedSecrets(wire).isEmpty)
        #expect(!wire.contains(RepromptHost.masterPassword))
        let result = try response.decodeResult(NativePasskeyAssertResult.self)
        #expect(result.itemId == fixture.repromptPasskey.itemId)
        #expect(try repromptAuthenticatorFlags(result.authenticatorData) & userVerifiedFlag != 0)
        #expect(fixture.engine.verifyMasterPasswordCallCount == verificationsBefore + 1)
        #expect(fixture.keychainBackend.biometryOnlyLoadReasons.count == before.verifierReads)
        #expect(fixture.keychainBackend.authenticatedLoadReasons.isEmpty)
        #expect(fixture.biometrics.authenticateCallCount == before.userVerifications)
        #expect(fixture.engine.assertPasskeyCallCount == before.assertCalls + 1)
        #expect(fixture.store.frecency[fixture.repromptPasskey.itemId] != nil)
    }

    @Test(arguments: [false, true])
    @MainActor
    func aWrongMasterPasswordSignsNothingAndNeverFallsBackToTouchId(withFlag: Bool) async throws {
        let fixture = try await PasskeyRepromptHost()
        defer { fixture.tearDown() }
        #expect(fixture.store.canVerifyWithBiometrics)
        let before = SigningSnapshot(fixture)
        var overrides = masterPassword(RepromptHost.wrongPassword)
        if withFlag {
            overrides.merge(biometricReprompt) { _, new in new }
        }

        let (response, wire) = try await fixture.assert(fixture.repromptPasskey, overrides)

        #expect(response.error?.code == .authFailed)
        #expect(!wire.contains(RepromptHost.wrongPassword))
        expectNothingSigned(fixture, since: before, response, wire)
        #expect(fixture.keychainBackend.biometryOnlyLoadReasons.count == before.verifierReads)
        #expect(fixture.biometrics.authenticateCallCount == before.userVerifications)
    }

    @Test
    @MainActor
    func bothFieldsClearWithTheMasterPasswordAlone() async throws {
        let fixture = try await PasskeyRepromptHost()
        defer { fixture.tearDown() }
        #expect(fixture.store.canVerifyWithBiometrics)
        let before = SigningSnapshot(fixture)

        let (response, _) = try await fixture.assert(
            fixture.repromptPasskey,
            masterPassword().merging(biometricReprompt) { _, new in new }
        )

        #expect(response.ok)
        #expect(fixture.keychainBackend.biometryOnlyLoadReasons.count == before.verifierReads)
        #expect(fixture.biometrics.authenticateCallCount == before.userVerifications)
        #expect(fixture.engine.assertPasskeyCallCount == before.assertCalls + 1)
    }

    @Test(arguments: [true, false])
    @MainActor
    func aMasterPasswordLeavesANonRepromptItemOnTheUserVerificationPath(rightPassword: Bool) async throws {
        let password = rightPassword ? RepromptHost.masterPassword : RepromptHost.wrongPassword
        let fixture = try await PasskeyRepromptHost()
        defer { fixture.tearDown() }
        let verificationsBefore = fixture.engine.verifyMasterPasswordCallCount

        let (discouraged, _) = try await fixture.assert(
            fixture.plainPasskey,
            masterPassword(password).merging(["userVerification": .string("discouraged")]) { _, new in new }
        )
        #expect(discouraged.ok)
        let result = try discouraged.decodeResult(NativePasskeyAssertResult.self)
        #expect(try repromptAuthenticatorFlags(result.authenticatorData) & userVerifiedFlag == 0)
        #expect(fixture.biometrics.authenticateCallCount == 0)

        let (required, _) = try await fixture.assert(
            fixture.plainPasskey,
            masterPassword(password).merging(["requireUserVerification": .bool(true)]) { _, new in new }
        )
        #expect(required.ok)
        #expect(fixture.biometrics.authenticateCallCount == 1)
        #expect(fixture.engine.verifyMasterPasswordCallCount == verificationsBefore)
        #expect(fixture.keychainBackend.biometryOnlyLoadReasons.isEmpty)
    }

    @Test(arguments: [false, true])
    @MainActor
    func aLockDuringTheMasterPasswordCheckSignsNothing(unlockAgain: Bool) async throws {
        let fixture = try await PasskeyRepromptHost()
        defer { fixture.tearDown() }
        let before = SigningSnapshot(fixture)
        let gate = OneShotGate()
        fixture.engine.verifyGate = gate

        let pending = Task { @MainActor in
            try await fixture.assert(fixture.repromptPasskey, masterPassword())
        }
        try await gate.waitUntilEntered()
        try await fixture.store.lock()
        if unlockAgain {
            try await fixture.store.unlockWithPassword(RepromptHost.masterPassword)
            await fixture.store.settleBiometricKeyOperations()
        }
        gate.open()

        let (response, wire) = try await pending.value
        #expect(response.error?.code == .locked)
        #expect(!wire.contains(RepromptHost.masterPassword))
        expectNothingSigned(fixture, since: before, response, wire)
        #expect(fixture.store.status == (unlockAgain ? .unlocked : .locked))
        #expect(fixture.keychainBackend.biometryOnlyLoadReasons.count == before.verifierReads)
    }

    @Test
    @MainActor
    func anItemTrashedDuringTheMasterPasswordCheckIsNotSigned() async throws {
        let fixture = try await PasskeyRepromptHost()
        defer { fixture.tearDown() }
        let before = SigningSnapshot(fixture)
        let gate = OneShotGate()
        fixture.engine.verifyGate = gate

        let pending = Task { @MainActor in
            try await fixture.assert(fixture.repromptPasskey, masterPassword())
        }
        try await gate.waitUntilEntered()
        try await fixture.store.softDeleteItem(id: fixture.repromptPasskey.itemId)
        gate.open()

        let (response, wire) = try await pending.value
        expectNothingSigned(fixture, since: before, response, wire)
        #expect(fixture.keychainBackend.biometryOnlyLoadReasons.count == before.verifierReads)
    }

    @Test
    @MainActor
    func aMasterPasswordDoesNotClearAnItemThatTurnsRepromptDuringUserVerification() async throws {
        let fixture = try await PasskeyRepromptHost()
        defer { fixture.tearDown() }
        let plainId = fixture.plainPasskey.itemId
        let counterBefore = fixture.counter(plainId)
        let assertCallsBefore = fixture.engine.assertPasskeyCallCount
        let verificationsBefore = fixture.engine.verifyMasterPasswordCallCount
        let userVerification = AsyncGate()
        fixture.biometrics.authenticateGate = { await userVerification.wait() }

        let pending = Task { @MainActor in
            try await fixture.assert(
                fixture.plainPasskey,
                masterPassword().merging(["requireUserVerification": .bool(true)]) { _, new in new }
            )
        }
        _ = try await eventually { userVerification.waitingCount > 0 ? true : nil }
        try await fixture.setReprompt(true, on: plainId)
        userVerification.open()

        let (response, wire) = try await pending.value
        #expect(response.error?.code.rawValue == "repromptRequired")
        #expect(!wire.contains("signature"))
        #expect(fixture.engine.assertPasskeyCallCount == assertCallsBefore)
        #expect(fixture.counter(plainId) == counterBefore)
        #expect(fixture.store.frecency[plainId] == nil)
        #expect(fixture.engine.verifyMasterPasswordCallCount == verificationsBefore)
    }

    @Test
    @MainActor
    func anErrorDuringAMasterPasswordRequestDoesNotEchoThePassword() async throws {
        let fixture = try await PasskeyRepromptHost()
        defer { fixture.tearDown() }
        fixture.engine.assertPasskeyFailure = .Crypto(message: "signing failed for \(RepromptHost.masterPassword)")

        let (response, wire) = try await fixture.assert(fixture.repromptPasskey, masterPassword())

        #expect(response.error?.code == .internalError)
        #expect(response.error?.message.contains(RepromptHost.masterPassword) == false)
        #expect(!wire.contains(RepromptHost.masterPassword))
        #expect(!wire.contains("signature"))
    }
}
