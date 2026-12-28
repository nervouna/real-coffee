import CryptoKit
import Foundation

public extension FfiVaultEngineProtocol {
    func matchesWebsiteIconAccount(baseUrl: String, email: String, userId: String, deviceId: String) -> Bool {
        false
    }
}

struct WebsiteIconRequest: Sendable {
    let url: URL
    let key: String

    init?(item: FfiVaultItem, account: KeychainAccountMetadata, userID: String, generation: String) {
        guard !userID.isEmpty, !generation.isEmpty, item.cipherType == .login, !item.isApiCredential,
              let login = item.login,
              let host = login.uris.lazy.compactMap({ Self.host($0.uri) }).first,
              let base = URL(string: account.baseUrl, encodingInvalidCharacters: false),
              let server = base.host, !server.isEmpty,
              base.user == nil, base.password == nil, base.query == nil, base.fragment == nil
        else { return nil }

        let loopback = ["127.0.0.1", "localhost", "[::1]"].contains(server.lowercased())
        let scheme = base.scheme?.lowercased()
        guard scheme == "https" || (scheme == "http" && loopback) else { return nil }

        url = base.appending(path: "icons/\(host)/icon.png", directoryHint: .notDirectory)
        let scope = [url.absoluteString, account.deviceId, account.email, userID, generation]
        guard let encoded = try? JSONEncoder().encode(scope) else { return nil }
        key = Self.digest(encoded)
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func host(_ address: String?) -> String? {
        guard let address, !address.contains("\\"),
              let url = URL(string: address),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              var host = url.host(percentEncoded: true)?.lowercased()
        else { return nil }
        if host.hasSuffix(".") {
            host.removeLast()
        }
        guard host.utf8.count <= 253 else { return nil }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count > 1, let top = labels.last, top != "localhost",
              !top.allSatisfy(\.isNumber),
              !(top.hasPrefix("0x") && top.dropFirst(2).allSatisfy(\.isHexDigit))
        else { return nil }
        for label in labels {
            guard (1...63).contains(label.utf8.count), label.first != "-", label.last != "-",
                  label.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") })
            else { return nil }
        }
        return host
    }
}

final class WebsiteIconHTTP: NSObject, URLSessionTaskDelegate {
    static let byteLimit = 256 * 1024
    private static let delegate = WebsiteIconHTTP()
    private static let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)

    static var configuration: URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        return config
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            return (.performDefaultHandling, nil)
        }
        return (.cancelAuthenticationChallenge, nil)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        await urlSession(session, didReceive: challenge)
    }

    static func fetch(_ url: URL) async -> Data? {
        guard !Task.isCancelled else { return nil }
        do {
            var request = URLRequest(url: url)
            request.httpShouldHandleCookies = false
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            let (bytes, response) = try await session.bytes(for: request, delegate: delegate)
            defer { bytes.task.cancel() }
            return try await body(bytes, response: response, for: url)
        } catch {
            return nil
        }
    }

    static func body<Bytes: AsyncSequence>(
        _ bytes: Bytes, response: URLResponse, for url: URL
    ) async throws -> Data? where Bytes.Element == UInt8 {
        let types = [
            "image/png", "image/x-icon", "image/vnd.microsoft.icon",
            "image/jpeg", "image/gif", "image/webp", "image/bmp",
        ]
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == url,
              let type = http.mimeType, types.contains(type.lowercased()),
              http.value(forHTTPHeaderField: "Content-Type")?.contains(",") == false
        else { return nil }
        if let encoding = http.value(forHTTPHeaderField: "Content-Encoding"), encoding.lowercased() != "identity" {
            return nil
        }
        var length: Int?
        if let header = http.value(forHTTPHeaderField: "Content-Length") {
            guard http.value(forHTTPHeaderField: "Transfer-Encoding") == nil,
                  header.allSatisfy(\.isNumber), let size = Int(header), (1...byteLimit).contains(size)
            else { return nil }
            length = size
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < byteLimit, !Task.isCancelled else { return nil }
            data.append(byte)
        }
        guard !data.isEmpty, length == nil || data.count == length else { return nil }
        return data
    }
}
