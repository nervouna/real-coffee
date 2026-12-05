import Foundation
#if os(macOS)
import Security
#endif

public enum NativeMessagingCallerRejection: Error, Sendable, Equatable {
    case originMissing
    case originNotAllowed
    case parentSignatureInvalid
}

public protocol NativeMessagingCallerVerifier: Sendable {
    func verify(callerOrigin: String?) throws
}

public protocol NativeMessagingParentProcessChecker: Sendable {
    func verifyParentProcess() throws
}

public struct ManifestNativeMessagingCallerVerifier: NativeMessagingCallerVerifier {
    private let browsers: [NativeMessagingBrowser]
    private let applicationSupportDirectory: URL?
    private let parentChecker: any NativeMessagingParentProcessChecker

    public init(
        browsers: [NativeMessagingBrowser] = NativeMessagingBrowser.allCases,
        applicationSupportDirectory: URL? = nil,
        parentChecker: any NativeMessagingParentProcessChecker = Self.defaultParentChecker
    ) {
        self.browsers = browsers
        self.applicationSupportDirectory = applicationSupportDirectory
        self.parentChecker = parentChecker
    }

    public static var defaultParentChecker: any NativeMessagingParentProcessChecker {
        #if os(macOS)
        return ChromeCodeSignatureParentChecker()
        #else
        return RejectingParentChecker()
        #endif
    }

    public func verify(callerOrigin: String?) throws {
        guard let callerOrigin, !callerOrigin.isEmpty else {
            throw NativeMessagingCallerRejection.originMissing
        }
        guard allowedOrigins().contains(callerOrigin) else {
            throw NativeMessagingCallerRejection.originNotAllowed
        }
        try parentChecker.verifyParentProcess()
    }

    public func allowedOrigins() -> Set<String> {
        var origins = Set<String>()
        let decoder = JSONDecoder()
        for browser in browsers {
            guard let url = try? NativeMessagingManifestInstaller.manifestURL(
                for: browser,
                applicationSupportDirectory: applicationSupportDirectory
            ),
                let data = try? Data(contentsOf: url),
                let manifest = try? decoder.decode(NativeMessagingHostManifest.self, from: data),
                manifest.name == NativeMessagingManifestInstaller.hostName
            else {
                continue
            }
            origins.formUnion(manifest.allowedOrigins)
        }
        return origins
    }
}

struct RejectingParentChecker: NativeMessagingParentProcessChecker {
    func verifyParentProcess() throws {
        throw NativeMessagingCallerRejection.parentSignatureInvalid
    }
}

#if os(macOS)
public struct ChromeCodeSignatureParentChecker: NativeMessagingParentProcessChecker {
    public static let requirementString =
        "anchor apple generic and certificate leaf[subject.OU] = \"EQHXZ8M8AV\""
        + " and (identifier \"com.google.Chrome\" or identifier \"com.google.Chrome.beta\""
        + " or identifier \"com.google.Chrome.dev\" or identifier \"com.google.Chrome.canary\")"

    public init() {}

    public func verifyParentProcess() throws {
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(Self.requirementString as CFString, [], &requirement) == errSecSuccess,
              let requirement
        else {
            throw NativeMessagingCallerRejection.parentSignatureInvalid
        }
        let attributes = [kSecGuestAttributePid: NSNumber(value: getppid())] as CFDictionary
        var guest: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &guest) == errSecSuccess,
              let guest,
              SecCodeCheckValidity(guest, [], requirement) == errSecSuccess
        else {
            throw NativeMessagingCallerRejection.parentSignatureInvalid
        }
    }
}
#endif
