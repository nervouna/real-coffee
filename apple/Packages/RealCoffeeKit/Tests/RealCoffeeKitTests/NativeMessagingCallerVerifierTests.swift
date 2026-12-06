import Foundation
import Testing
@testable import RealCoffeeKit
#if os(macOS)
import Security
#endif

private struct StubParentChecker: NativeMessagingParentProcessChecker {
    let outcome: Result<Void, NativeMessagingCallerRejection>

    func verifyParentProcess() throws {
        try outcome.get()
    }
}

private struct StubCallerVerifier: NativeMessagingCallerVerifier {
    let outcome: Result<Void, NativeMessagingCallerRejection>

    func verify(callerOrigin: String?) throws {
        try outcome.get()
    }
}

private let allowedExtensionId = "abcdefghijklmnopabcdefghijklmnop"
private let allowedOrigin = "chrome-extension://\(allowedExtensionId)/"

@Suite
struct NativeMessagingCallerVerifierTests {
    private func makeVerifier(
        installManifest: Bool = true,
        browsers: [NativeMessagingBrowser] = [.chrome],
        parent: Result<Void, NativeMessagingCallerRejection> = .success(())
    ) throws -> (verifier: ManifestNativeMessagingCallerVerifier, tempDir: URL) {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-caller-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        if installManifest {
            try NativeMessagingManifestInstaller.installManifest(
                extensionId: allowedExtensionId,
                hostExecutablePath: "/Applications/Real Coffee.app/Contents/Helpers/host",
                browsers: browsers,
                applicationSupportDirectory: tempDir
            )
        }
        let verifier = ManifestNativeMessagingCallerVerifier(
            browsers: NativeMessagingBrowser.allCases,
            applicationSupportDirectory: tempDir,
            parentChecker: StubParentChecker(outcome: parent)
        )
        return (verifier, tempDir)
    }

    @Test
    func acceptsOriginListedInInstalledManifest() throws {
        let (verifier, tempDir) = try makeVerifier()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        try verifier.verify(callerOrigin: allowedOrigin)
    }

    @Test
    func readsOriginsFromEveryInstalledBrowserManifest() throws {
        let (verifier, tempDir) = try makeVerifier()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let source = try NativeMessagingManifestInstaller.manifestURL(
            for: .chrome,
            applicationSupportDirectory: tempDir
        )
        let target = try NativeMessagingManifestInstaller.manifestURL(
            for: .brave,
            applicationSupportDirectory: tempDir
        )
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.moveItem(at: source, to: target)

        try verifier.verify(callerOrigin: allowedOrigin)
    }

    @Test
    func rejectsOriginsAbsentFromManifest() throws {
        let (verifier, tempDir) = try makeVerifier()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let other = "chrome-extension://ponmlkjihgfedcbaponmlkjihgfedcba/"
        #expect(throws: NativeMessagingCallerRejection.originNotAllowed) {
            try verifier.verify(callerOrigin: other)
        }
        #expect(throws: NativeMessagingCallerRejection.originNotAllowed) {
            try verifier.verify(callerOrigin: "chrome-extension://\(allowedExtensionId)")
        }
        #expect(throws: NativeMessagingCallerRejection.originNotAllowed) {
            try verifier.verify(callerOrigin: "https://example.com/")
        }
    }

    @Test
    func rejectsMissingOrEmptyOrigin() throws {
        let (verifier, tempDir) = try makeVerifier()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        #expect(throws: NativeMessagingCallerRejection.originMissing) {
            try verifier.verify(callerOrigin: nil)
        }
        #expect(throws: NativeMessagingCallerRejection.originMissing) {
            try verifier.verify(callerOrigin: "")
        }
    }

    @Test
    func rejectsEveryOriginWhenNoManifestIsInstalled() throws {
        let (verifier, tempDir) = try makeVerifier(installManifest: false)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        #expect(throws: NativeMessagingCallerRejection.originNotAllowed) {
            try verifier.verify(callerOrigin: allowedOrigin)
        }
    }

    @Test
    func rejectsWhenParentSignatureCheckFails() throws {
        let (verifier, tempDir) = try makeVerifier(parent: .failure(.parentSignatureInvalid))
        defer { try? FileManager.default.removeItem(at: tempDir) }

        #expect(throws: NativeMessagingCallerRejection.parentSignatureInvalid) {
            try verifier.verify(callerOrigin: allowedOrigin)
        }
    }

    @Test
    func rejectionWritesExactlyOneCallerRejectedFrame() throws {
        let pipe = Pipe()
        let admitted = NativeMessagingHostServer.admit(
            arguments: ["host", allowedOrigin],
            verifier: StubCallerVerifier(outcome: .failure(.originNotAllowed)),
            output: pipe.fileHandleForWriting
        )
        try pipe.fileHandleForWriting.close()

        #expect(!admitted)
        let frame = try #require(try NativeMessagingCodec.readFrame(from: pipe.fileHandleForReading))
        #expect(String(decoding: frame, as: UTF8.self) == "{\"ok\":false,\"error\":\"callerRejected\"}")
        #expect(try NativeMessagingCodec.readFrame(from: pipe.fileHandleForReading) == nil)
    }

    @Test
    func missingArgumentIsPassedAsMissingOrigin() throws {
        let (verifier, tempDir) = try makeVerifier()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pipe = Pipe()

        let admitted = NativeMessagingHostServer.admit(
            arguments: ["host"],
            verifier: verifier,
            output: pipe.fileHandleForWriting
        )
        try pipe.fileHandleForWriting.close()

        #expect(!admitted)
        let frame = try #require(try NativeMessagingCodec.readFrame(from: pipe.fileHandleForReading))
        #expect(String(decoding: frame, as: UTF8.self) == "{\"ok\":false,\"error\":\"callerRejected\"}")
    }

    @Test
    func acceptedCallerWritesNothing() throws {
        let pipe = Pipe()
        let admitted = NativeMessagingHostServer.admit(
            arguments: ["host", allowedOrigin],
            verifier: StubCallerVerifier(outcome: .success(())),
            output: pipe.fileHandleForWriting
        )
        try pipe.fileHandleForWriting.close()

        #expect(admitted)
        #expect(try NativeMessagingCodec.readFrame(from: pipe.fileHandleForReading) == nil)
    }

    #if os(macOS)
    @Test
    func chromeRequirementIsValidAndRejectsTheTestRunnerParent() throws {
        var requirement: SecRequirement?
        let status = SecRequirementCreateWithString(
            ChromeCodeSignatureParentChecker.requirementString as CFString,
            [],
            &requirement
        )
        #expect(status == errSecSuccess)

        #expect(throws: NativeMessagingCallerRejection.parentSignatureInvalid) {
            try ChromeCodeSignatureParentChecker().verifyParentProcess()
        }
    }
    #endif
}
