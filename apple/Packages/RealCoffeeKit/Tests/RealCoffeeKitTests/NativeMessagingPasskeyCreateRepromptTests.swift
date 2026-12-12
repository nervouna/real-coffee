import Foundation
import Testing
@testable import RealCoffeeKit

private let repromptTargetId = "rp-1"
private let plainTargetId = "plain-1"

private struct CreateSnapshot {
    let createCalls: Int
    let targetCredentials: [FfiVaultFido2Credential]
    let verifierReads: Int
    let userVerifications: Int

    @MainActor
    init(_ fixture: PasskeyRepromptHost, target: String = repromptTargetId) {
        createCalls = fixture.engine.createPasskeyCallCount
        targetCredentials = fixture.engine.storedItems.first { $0.id == target }?.login?.fido2Credentials ?? []
        verifierReads = fixture.keychainBackend.biometryOnlyLoadReasons.count
        userVerifications = fixture.biometrics.authenticateCallCount
    }
}

@MainActor
private func create(
    _ fixture: PasskeyRepromptHost,
    target: String? = repromptTargetId,
    _ overrides: [String: JSONValue] = [:]
) async throws -> (response: NativeMessagingResponse, wire: String) {
    var params = PasskeyRepromptHost.createParams(userHandle: "dXNlci1oYW5kbGUtMw")
    if let target {
        params["targetItemId"] = .string(target)
    }
    params.merge(overrides) { _, new in new }
    return try await fixture.host.call("passkey_create", params)
}

@Suite
struct NativeMessagingPasskeyCreateRepromptTests {
    private let userVerifiedFlag: UInt8 = 0x04
    private let biometricReprompt: [String: JSONValue] = ["biometricReprompt": .bool(true)]

    @MainActor
    private func masterPassword(_ password: String = RepromptHost.masterPassword) -> [String: JSONValue] {
        ["masterPassword": .string(password)]
    }

    @MainActor
    private func expectNothingCreated(
        _ fixture: PasskeyRepromptHost,
        since before: CreateSnapshot,
        _ response: NativeMessagingResponse,
        _ wire: String
    ) {
        #expect(!response.ok)
        #expect(!wire.contains("attestationObject"))
        #expect(fixture.engine.createPasskeyCallCount == before.createCalls)
        #expect(CreateSnapshot(fixture).targetCredentials == before.targetCredentials)
        #expect(fixture.host.leakedSecrets(wire).isEmpty)
    }

    @Test(arguments: [
        ["requireUserVerification": .bool(true)],
        ["userVerification": .string("discouraged")],
    ] as [[String: JSONValue]])
    @MainActor
    func biometricRepromptSavesOntoTheRepromptItemAfterOneVerifierCheckInsteadOfUserVerification(
        _ preference: [String: JSONValue]
    ) async throws {
        let fixture = try await PasskeyRepromptHost()
        defer { fixture.tearDown() }
        #expect(fixture.store.canVerifyWithBiometrics)
        let before = CreateSnapshot(fixture)
        #expect(before.targetCredentials.isEmpty)

        let (response, wire) = try await create(fixture, biometricReprompt.merging(preference) { _, new in new })

        #expect(response.ok)
        #expect(fixture.host.leakedSecrets(wire).isEmpty)
        let result = try response.decodeResult(NativePasskeyCreateResult.self)
        #expect(result.itemId == repromptTargetId)
        #expect(try repromptAuthenticatorFlags(result.authenticatorData) & userVerifiedFlag != 0)
        let saved = CreateSnapshot(fixture).targetCredentials
        #expect(saved.count == 1)
        #expect(fixture.engine.createPasskeyCallCount == before.createCalls + 1)
        #expect(fixture.keychainBackend.biometryOnlyLoadReasons.count == before.verifierReads + 1)
        let reason = try #require(fixture.keychainBackend.biometryOnlyLoadReasons.last)
        #expect(reason.contains(PasskeyRepromptHost.rpId))
        #expect(reason != NativeMessagingDispatcher.passkeyRepromptReason(rpId: PasskeyRepromptHost.rpId))
        #expect(fixture.keychainBackend.authenticatedLoadReasons.isEmpty)
        #expect(fixture.biometrics.authenticateCallCount == before.userVerifications)
    }

    @Test(arguments: [nil, false] as [Bool?])
    @MainActor
    func withoutTheFlagARepromptTargetIsRefusedAndTheVerifierNeverRuns(flag: Bool?) async throws {
        let fixture = try await PasskeyRepromptHost()
        defer { fixture.tearDown() }
        let before = CreateSnapshot(fixture)
        var overrides: [String: JSONValue] = ["requireUserVerification": .bool(true)]
        if let flag {
            overrides["biometricReprompt"] = .bool(flag)
        }

        let (response, wire) = try await create(fixture, overrides)

        #expect(response.error?.code.rawValue == "repromptRequired")
        expectNothingCreated(fixture, since: before, response, wire)
        #expect(fixture.keychainBackend.biometryOnlyLoadReasons.count == before.verifierReads)
        #expect(fixture.biometrics.authenticateCallCount == before.userVerifications)
    }

    @Test
    @MainActor
    func anUnavailableVerifierRefusesWithoutPrompting() async throws {
        let fixture = try await PasskeyRepromptHost()
        defer { fixture.tearDown() }
        fixture.biometrics.available = false
        #expect(!fixture.store.canVerifyWithBiometrics)
        let before = CreateSnapshot(fixture)

        let (response, wire) = try await create(fixture, biometricReprompt)

        #expect(response.error?.code == .biometricsUnavailable)
        expectNothingCreated(fixture, since: before, response, wire)
        #expect(fixture.keychainBackend.biometryOnlyLoadReasons.count == before.verifierReads)
        #expect(fixture.biometrics.authenticateCallCount == before.userVerifications)
    }

    @Test(arguments: [false, true])
    @MainActor
    func disabledBiometricUnlockRefusesEvenWhenADevicePasswordWouldPass(allowDevicePasscodeFallback: Bool) async throws {
        let fixture = try await PasskeyRepromptHost(allowDevicePasscodeFallback: allowDevicePasscodeFallback)
        defer { fixture.tearDown() }
        fixture.store.isBiometricUnlockEnabled = false
        await fixture.store.settleBiometricKeyOperations()
        let before = CreateSnapshot(fixture)

        let (response, wire) = try await create(
            fixture,
            biometricReprompt.merging(["requireUserVerification": .bool(true)]) { _, new in new }
        )

        #expect(response.error?.code == .biometricsUnavailable)
        expectNothingCreated(fixture, since: before, response, wire)
        #expect(fixture.keychainBackend.biometryOnlyLoadReasons.count == before.verifierReads)
        #expect(fixture.biometrics.authenticateCallCount == before.userVerifications)
    }

    @Test(arguments: [BiometricAuthError.cancelled, .userFallback, .failed("Not recognized")])
    @MainActor
    func anAbandonedOrFailedVerifierRefuses(_ failure: BiometricAuthError) async throws {
        let fixture = try await PasskeyRepromptHost()
        defer { fixture.tearDown() }
        fixture.biometrics.nextResult = .failure(failure)
        let before = CreateSnapshot(fixture)

        let (response, wire) = try await create(fixture, biometricReprompt)

        #expect(response.error?.code.rawValue == "repromptRequired")
        expectNothingCreated(fixture, since: before, response, wire)
        #expect(fixture.keychainBackend.biometryOnlyLoadReasons.count == before.verifierReads + 1)
        #expect(fixture.biometrics.authenticateCallCount == before.userVerifications)
    }

    @Test
    @MainActor
    func anUnavailableCheckAnswersBiometricsUnavailable() async throws {
        let fixture = try await PasskeyRepromptHost()
        defer { fixture.tearDown() }
        fixture.biometrics.nextResult = .failure(.unavailable("Lockout"))
        let before = CreateSnapshot(fixture)

        let (response, wire) = try await create(fixture, biometricReprompt)

        #expect(response.error?.code == .biometricsUnavailable)
        expectNothingCreated(fixture, since: before, response, wire)
        #expect(fixture.keychainBackend.biometryOnlyLoadReasons.count == before.verifierReads + 1)
        #expect(fixture.biometrics.authenticateCallCount == before.userVerifications)
    }

    @Test
    @MainActor
    func aStoredKeyThatDoesNotMatchTheSessionRefuses() async throws {
        let fixture = try await PasskeyRepromptHost()
        defer { fixture.tearDown() }
        try fixture.store.keychainStore.saveUserKey(Data(repeating: 0x55, count: 64))
        let before = CreateSnapshot(fixture)

        let (response, wire) = try await create(fixture, biometricReprompt)

        #expect(response.error?.code.rawValue == "repromptRequired")
        expectNothingCreated(fixture, since: before, response, wire)
        #expect(fixture.keychainBackend.biometryOnlyLoadReasons.count == before.verifierReads + 1)
        #expect(fixture.biometrics.authenticateCallCount == before.userVerifications)
    }

    @Test(arguments: [false, true])
    @MainActor
    func aLockDuringTheVerifierCreatesNothing(unlockAgain: Bool) async throws {
        let fixture = try await PasskeyRepromptHost()
        defer { fixture.tearDown() }
        let before = CreateSnapshot(fixture)
        let gate = OneShotGate()
        fixture.keychainBackend.biometryOnlyGate = { gate.pass() }

        let pending = Task { @MainActor in
            try await create(fixture, biometricReprompt)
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
        expectNothingCreated(fixture, since: before, response, wire)
        #expect(fixture.store.status == (unlockAgain ? .unlocked : .locked))
    }

    @Test
    @MainActor
    func aRequestCancelledDuringTheVerifierCreatesNothing() async throws {
        let fixture = try await PasskeyRepromptHost()
        defer { fixture.tearDown() }
        let before = CreateSnapshot(fixture)
        let gate = OneShotGate()
        fixture.keychainBackend.biometryOnlyGate = { gate.pass() }

        let pending = Task { @MainActor in
            try await create(fixture, biometricReprompt)
        }
        try await gate.waitUntilEntered()
        pending.cancel()
        gate.open()

        let (response, wire) = try await pending.value
        #expect(response.error?.code == .locked)
        expectNothingCreated(fixture, since: before, response, wire)
    }

    @Test(arguments: [nil, plainTargetId] as [String?])
    @MainActor
    func theFlagLeavesANewItemOrAPlainTargetOnTheUserVerificationPath(target: String?) async throws {
        let fixture = try await PasskeyRepromptHost()
        defer { fixture.tearDown() }
        let before = CreateSnapshot(fixture)

        let (response, _) = try await create(
            fixture,
            target: target,
            biometricReprompt.merging(["requireUserVerification": .bool(true)]) { _, new in new }
        )

        #expect(response.ok)
        let result = try response.decodeResult(NativePasskeyCreateResult.self)
        if let target {
            #expect(result.itemId == target)
        } else {
            #expect(result.itemId != repromptTargetId)
        }
        #expect(fixture.biometrics.authenticateCallCount == before.userVerifications + 1)
        #expect(fixture.keychainBackend.biometryOnlyLoadReasons.count == before.verifierReads)
        #expect(fixture.engine.createPasskeyCallCount == before.createCalls + 1)
    }

    @Test(arguments: [false, true])
    @MainActor
    func aPassingUserVerificationNeverClearsARepromptTarget(allowDevicePasscodeFallback: Bool) async throws {
        let fixture = try await PasskeyRepromptHost(allowDevicePasscodeFallback: allowDevicePasscodeFallback)
        defer { fixture.tearDown() }
        try await fixture.store.lock()
        try await fixture.store.unlockWithBiometrics()
        #expect(fixture.store.status == .unlocked)
        let before = CreateSnapshot(fixture)

        for preference in ["required", "preferred"] {
            let (response, wire) = try await create(fixture, ["userVerification": .string(preference)])
            #expect(response.error?.code.rawValue == "repromptRequired")
            expectNothingCreated(fixture, since: before, response, wire)
        }
        #expect(fixture.keychainBackend.biometryOnlyLoadReasons.count == before.verifierReads)
    }

    @Test
    @MainActor
    func aCreatedItemThatTurnsOutToNeedRepromptIsNotReturned() async throws {
        let fixture = try await PasskeyRepromptHost()
        defer { fixture.tearDown() }
        let index = try #require(fixture.engine.storedItems.firstIndex { $0.id == plainTargetId })
        fixture.engine.storedItems[index].reprompt = 1
        let before = CreateSnapshot(fixture, target: plainTargetId)

        let (response, wire) = try await create(
            fixture,
            target: plainTargetId,
            biometricReprompt.merging(["requireUserVerification": .bool(true)]) { _, new in new }
        )

        #expect(response.error?.code.rawValue == "repromptRequired")
        #expect(!wire.contains("attestationObject"))
        #expect(fixture.engine.createPasskeyCallCount == before.createCalls + 1)
        #expect(fixture.keychainBackend.biometryOnlyLoadReasons.count == before.verifierReads)
    }

    @Test
    @MainActor
    func anItemThatTurnsRepromptDuringUserVerificationIsNotCreatedOnto() async throws {
        let fixture = try await PasskeyRepromptHost()
        defer { fixture.tearDown() }
        let before = CreateSnapshot(fixture, target: plainTargetId)
        let userVerification = AsyncGate()
        fixture.biometrics.authenticateGate = { await userVerification.wait() }

        let pending = Task { @MainActor in
            try await create(fixture, target: plainTargetId, ["requireUserVerification": .bool(true)])
        }
        _ = try await eventually { userVerification.waitingCount > 0 ? true : nil }
        try await fixture.setReprompt(true, on: plainTargetId)
        userVerification.open()

        let (response, wire) = try await pending.value
        #expect(response.error?.code.rawValue == "repromptRequired")
        #expect(!wire.contains("attestationObject"))
        #expect(fixture.engine.createPasskeyCallCount == before.createCalls)
        #expect(CreateSnapshot(fixture, target: plainTargetId).targetCredentials == before.targetCredentials)
        #expect(fixture.keychainBackend.biometryOnlyLoadReasons.count == before.verifierReads)
    }

    @Test
    @MainActor
    func eachRequestRunsItsOwnCheck() async throws {
        let fixture = try await PasskeyRepromptHost()
        defer { fixture.tearDown() }
        let before = CreateSnapshot(fixture)

        let (first, _) = try await create(fixture, biometricReprompt)
        #expect(first.ok)
        let afterFirst = CreateSnapshot(fixture)
        #expect(afterFirst.createCalls == before.createCalls + 1)

        fixture.biometrics.nextResult = .failure(.cancelled)
        let (second, secondWire) = try await create(fixture, biometricReprompt)
        #expect(second.error?.code.rawValue == "repromptRequired")
        expectNothingCreated(fixture, since: afterFirst, second, secondWire)

        let (unflagged, unflaggedWire) = try await create(fixture)
        #expect(unflagged.error?.code.rawValue == "repromptRequired")
        expectNothingCreated(fixture, since: afterFirst, unflagged, unflaggedWire)

        fixture.biometrics.nextResult = .success(())
        let (third, _) = try await create(fixture, biometricReprompt)
        #expect(third.ok)
        #expect(fixture.keychainBackend.biometryOnlyLoadReasons.count == afterFirst.verifierReads + 2)
        #expect(fixture.biometrics.authenticateCallCount == before.userVerifications)
        #expect(fixture.engine.createPasskeyCallCount == afterFirst.createCalls + 1)
    }

    @Test
    @MainActor
    func aVerifiedMasterPasswordSavesOntoTheRepromptTargetWithoutTouchId() async throws {
        let fixture = try await PasskeyRepromptHost()
        defer { fixture.tearDown() }
        fixture.biometrics.available = false
        #expect(!fixture.store.canVerifyWithBiometrics)
        let before = CreateSnapshot(fixture)
        let verificationsBefore = fixture.engine.verifyMasterPasswordCallCount

        let (response, wire) = try await create(
            fixture,
            masterPassword().merging(["userVerification": .string("discouraged")]) { _, new in new }
        )

        #expect(response.ok)
        #expect(fixture.host.leakedSecrets(wire).isEmpty)
        #expect(!wire.contains(RepromptHost.masterPassword))
        let result = try response.decodeResult(NativePasskeyCreateResult.self)
        #expect(result.itemId == repromptTargetId)
        #expect(try repromptAuthenticatorFlags(result.authenticatorData) & userVerifiedFlag != 0)
        #expect(CreateSnapshot(fixture).targetCredentials.count == 1)
        #expect(fixture.engine.createPasskeyCallCount == before.createCalls + 1)
        #expect(fixture.engine.verifyMasterPasswordCallCount == verificationsBefore + 1)
        #expect(fixture.keychainBackend.biometryOnlyLoadReasons.count == before.verifierReads)
        #expect(fixture.keychainBackend.authenticatedLoadReasons.isEmpty)
        #expect(fixture.biometrics.authenticateCallCount == before.userVerifications)
    }

    @Test(arguments: [false, true])
    @MainActor
    func aWrongMasterPasswordSavesNothingAndNeverFallsBackToTouchId(withFlag: Bool) async throws {
        let fixture = try await PasskeyRepromptHost()
        defer { fixture.tearDown() }
        #expect(fixture.store.canVerifyWithBiometrics)
        let before = CreateSnapshot(fixture)
        var overrides = masterPassword(RepromptHost.wrongPassword)
        if withFlag {
            overrides.merge(biometricReprompt) { _, new in new }
        }

        let (response, wire) = try await create(fixture, overrides)

        #expect(response.error?.code == .authFailed)
        #expect(!wire.contains(RepromptHost.wrongPassword))
        expectNothingCreated(fixture, since: before, response, wire)
        #expect(fixture.keychainBackend.biometryOnlyLoadReasons.count == before.verifierReads)
        #expect(fixture.biometrics.authenticateCallCount == before.userVerifications)
    }

    @Test
    @MainActor
    func bothFieldsClearWithTheMasterPasswordAlone() async throws {
        let fixture = try await PasskeyRepromptHost()
        defer { fixture.tearDown() }
        #expect(fixture.store.canVerifyWithBiometrics)
        let before = CreateSnapshot(fixture)

        let (response, _) = try await create(fixture, masterPassword().merging(biometricReprompt) { _, new in new })

        #expect(response.ok)
        #expect(fixture.keychainBackend.biometryOnlyLoadReasons.count == before.verifierReads)
        #expect(fixture.biometrics.authenticateCallCount == before.userVerifications)
        #expect(fixture.engine.createPasskeyCallCount == before.createCalls + 1)
    }

    @Test(arguments: [nil, plainTargetId] as [String?], [true, false])
    @MainActor
    func aMasterPasswordLeavesANewItemOrAPlainTargetOnTheUserVerificationPath(
        target: String?,
        rightPassword: Bool
    ) async throws {
        let password = rightPassword ? RepromptHost.masterPassword : RepromptHost.wrongPassword
        let fixture = try await PasskeyRepromptHost()
        defer { fixture.tearDown() }
        let before = CreateSnapshot(fixture)
        let verificationsBefore = fixture.engine.verifyMasterPasswordCallCount

        let (discouraged, _) = try await create(
            fixture,
            target: target,
            masterPassword(password).merging(["userVerification": .string("discouraged")]) { _, new in new }
        )
        #expect(discouraged.ok)
        let result = try discouraged.decodeResult(NativePasskeyCreateResult.self)
        #expect(result.itemId != repromptTargetId)
        #expect(try repromptAuthenticatorFlags(result.authenticatorData) & userVerifiedFlag == 0)
        #expect(fixture.biometrics.authenticateCallCount == before.userVerifications)

        let (required, _) = try await create(
            fixture,
            target: target,
            masterPassword(password).merging([
                "requireUserVerification": .bool(true),
                "userHandle": .string("dXNlci1oYW5kbGUtNA"),
            ]) { _, new in new }
        )
        #expect(required.ok)
        #expect(fixture.biometrics.authenticateCallCount == before.userVerifications + 1)
        #expect(fixture.engine.verifyMasterPasswordCallCount == verificationsBefore)
        #expect(fixture.keychainBackend.biometryOnlyLoadReasons.count == before.verifierReads)
        #expect(fixture.engine.createPasskeyCallCount == before.createCalls + 2)
    }

    @Test(arguments: [false, true])
    @MainActor
    func aLockDuringTheMasterPasswordCheckCreatesNothing(unlockAgain: Bool) async throws {
        let fixture = try await PasskeyRepromptHost()
        defer { fixture.tearDown() }
        let before = CreateSnapshot(fixture)
        let gate = OneShotGate()
        fixture.engine.verifyGate = gate

        let pending = Task { @MainActor in
            try await create(fixture, masterPassword())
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
        expectNothingCreated(fixture, since: before, response, wire)
        #expect(fixture.store.status == (unlockAgain ? .unlocked : .locked))
        #expect(fixture.keychainBackend.biometryOnlyLoadReasons.count == before.verifierReads)
    }

    @Test
    @MainActor
    func aTargetTrashedDuringTheMasterPasswordCheckIsNotCreatedOnto() async throws {
        let fixture = try await PasskeyRepromptHost()
        defer { fixture.tearDown() }
        let before = CreateSnapshot(fixture)
        let gate = OneShotGate()
        fixture.engine.verifyGate = gate

        let pending = Task { @MainActor in
            try await create(fixture, masterPassword())
        }
        try await gate.waitUntilEntered()
        try await fixture.store.softDeleteItem(id: repromptTargetId)
        gate.open()

        let (response, wire) = try await pending.value
        expectNothingCreated(fixture, since: before, response, wire)
        #expect(fixture.keychainBackend.biometryOnlyLoadReasons.count == before.verifierReads)
    }

    @Test
    @MainActor
    func aMasterPasswordDoesNotClearATargetThatTurnsRepromptDuringUserVerification() async throws {
        let fixture = try await PasskeyRepromptHost()
        defer { fixture.tearDown() }
        let before = CreateSnapshot(fixture, target: plainTargetId)
        let verificationsBefore = fixture.engine.verifyMasterPasswordCallCount
        let userVerification = AsyncGate()
        fixture.biometrics.authenticateGate = { await userVerification.wait() }

        let pending = Task { @MainActor in
            try await create(
                fixture,
                target: plainTargetId,
                masterPassword().merging(["requireUserVerification": .bool(true)]) { _, new in new }
            )
        }
        _ = try await eventually { userVerification.waitingCount > 0 ? true : nil }
        try await fixture.setReprompt(true, on: plainTargetId)
        userVerification.open()

        let (response, wire) = try await pending.value
        #expect(response.error?.code.rawValue == "repromptRequired")
        #expect(!wire.contains("attestationObject"))
        #expect(fixture.engine.createPasskeyCallCount == before.createCalls)
        #expect(CreateSnapshot(fixture, target: plainTargetId).targetCredentials == before.targetCredentials)
        #expect(fixture.engine.verifyMasterPasswordCallCount == verificationsBefore)
    }

    @Test
    @MainActor
    func anErrorDuringAMasterPasswordRequestDoesNotEchoThePassword() async throws {
        let fixture = try await PasskeyRepromptHost()
        defer { fixture.tearDown() }
        fixture.engine.createPasskeyFailure = .Crypto(message: "saving failed for \(RepromptHost.masterPassword)")

        let (response, wire) = try await create(fixture, masterPassword())

        #expect(response.error?.code == .internalError)
        #expect(response.error?.message.contains(RepromptHost.masterPassword) == false)
        #expect(!wire.contains(RepromptHost.masterPassword))
        #expect(!wire.contains("attestationObject"))
    }
}
