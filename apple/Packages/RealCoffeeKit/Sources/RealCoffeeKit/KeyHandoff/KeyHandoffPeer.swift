#if os(macOS)
import Foundation
import Security

public struct KeyHandoffPeerSignature: Sendable, Equatable {
    public let identifier: String
    public let teamIdentifier: String?

    public init(identifier: String, teamIdentifier: String?) {
        self.identifier = identifier
        self.teamIdentifier = teamIdentifier
    }
}

public struct KeyHandoffPeerPolicy: Sendable, Equatable {
    public static let canonicalIdentifiers: Set<String> = [
        "io.damao.realcoffee",
        "io.damao.realcoffee.autofill",
        "io.damao.realcoffee.native-messaging-host",
    ]
    public static let developmentIdentifiers: Set<String> = [
        "io.damao.realcoffee.dev",
        "io.damao.realcoffee.dev.autofill",
        "io.damao.realcoffee.dev.native-messaging-host",
    ]

    let teamIdentifier: String?
    let identifiers: Set<String>

    init(teamIdentifier: String?, identifiers: Set<String>) {
        self.teamIdentifier = teamIdentifier
        self.identifiers = identifiers
    }

    public static func signed(teamIdentifier: String) -> KeyHandoffPeerPolicy {
        KeyHandoffPeerPolicy(teamIdentifier: teamIdentifier, identifiers: canonicalIdentifiers)
    }

    public static let unsigned = KeyHandoffPeerPolicy(teamIdentifier: nil, identifiers: developmentIdentifiers)

    public static func forOwnSignature(_ own: KeyHandoffPeerSignature) throws -> KeyHandoffPeerPolicy {
        if let team = own.teamIdentifier, canonicalIdentifiers.contains(own.identifier) {
            return .signed(teamIdentifier: team)
        }
        if own.teamIdentifier == nil, developmentIdentifiers.contains(own.identifier) {
            return .unsigned
        }
        throw KeyHandoffError.peerRejected
    }

    public func admits(_ peer: KeyHandoffPeerSignature) -> Bool {
        peer.teamIdentifier == teamIdentifier && identifiers.contains(peer.identifier)
    }
}

public protocol KeyHandoffPeerSignatureReading: Sendable {
    func signature(ofPeer token: audit_token_t) throws -> KeyHandoffPeerSignature
}

public struct CodeSignaturePeerReader: KeyHandoffPeerSignatureReading {
    public init() {}

    public func signature(ofPeer token: audit_token_t) throws -> KeyHandoffPeerSignature {
        var token = token
        let audit = withUnsafeBytes(of: &token) { Data($0) }
        guard let code = CodeSignatureCheck.guest(attributes: [kSecGuestAttributeAudit: audit]) else {
            throw KeyHandoffError.peerRejected
        }
        return try Self.signature(of: code)
    }

    public func ownSignature() throws -> KeyHandoffPeerSignature {
        var own: SecCode?
        guard SecCodeCopySelf([], &own) == errSecSuccess, let own else {
            throw KeyHandoffError.peerRejected
        }
        return try Self.signature(of: own)
    }

    static func signature(of code: SecCode) throws -> KeyHandoffPeerSignature {
        guard CodeSignatureCheck.satisfies(code, requirement: nil) else {
            throw KeyHandoffError.peerRejected
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else {
            throw KeyHandoffError.peerRejected
        }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info)
            == errSecSuccess,
            let info = info as? [String: Any],
            let identifier = info[kSecCodeInfoIdentifier as String] as? String,
            isPlainToken(identifier)
        else {
            throw KeyHandoffError.peerRejected
        }
        let team = info[kSecCodeInfoTeamIdentifier as String] as? String
        var requirement = "identifier \"\(identifier)\""
        if let team {
            guard isPlainToken(team) else {
                throw KeyHandoffError.peerRejected
            }
            requirement += " and anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
        }
        guard CodeSignatureCheck.satisfies(code, requirement: requirement) else {
            throw KeyHandoffError.peerRejected
        }
        return KeyHandoffPeerSignature(identifier: identifier, teamIdentifier: team)
    }

    private static func isPlainToken(_ value: String) -> Bool {
        !value.isEmpty && value.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || scalar == "." || scalar == "-" || scalar == "_")
        }
    }
}

public struct KeyHandoffPeerVerifier: Sendable {
    let policy: KeyHandoffPeerPolicy
    let reader: any KeyHandoffPeerSignatureReading

    public init(policy: KeyHandoffPeerPolicy, reader: any KeyHandoffPeerSignatureReading = CodeSignaturePeerReader()) {
        self.policy = policy
        self.reader = reader
    }

    public static func forCurrentProcess() throws -> KeyHandoffPeerVerifier {
        let reader = CodeSignaturePeerReader()
        return KeyHandoffPeerVerifier(policy: try .forOwnSignature(reader.ownSignature()), reader: reader)
    }

    func verify(_ token: audit_token_t) throws {
        let signature: KeyHandoffPeerSignature
        do {
            signature = try reader.signature(ofPeer: token)
        } catch {
            throw KeyHandoffError.peerRejected
        }
        guard policy.admits(signature) else {
            throw KeyHandoffError.peerRejected
        }
    }
}
#endif
