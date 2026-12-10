import Foundation

public enum NativeMessagingBrowser: String, CaseIterable, Sendable, Codable, Identifiable {
    case chrome
    case chromium
    case brave
    case arc
    case edge

    public var id: Self { self }

    public var displayName: String {
        switch self {
        case .chrome: return "Google Chrome"
        case .chromium: return "Chromium"
        case .brave: return "Brave"
        case .arc: return "Arc"
        case .edge: return "Microsoft Edge"
        }
    }

    public var verifiedBundleIdentifier: String? {
        switch self {
        case .chrome: return "com.google.Chrome"
        case .chromium, .brave, .arc, .edge: return nil
        }
    }

    public static var supported: [NativeMessagingBrowser] {
        allCases.filter { $0.verifiedBundleIdentifier != nil }
    }

    public static var unsupported: [NativeMessagingBrowser] {
        allCases.filter { $0.verifiedBundleIdentifier == nil }
    }

    public var relativeNativeMessagingHostsDirectory: String {
        switch self {
        case .chrome: return "Google/Chrome/NativeMessagingHosts"
        case .chromium: return "Chromium/NativeMessagingHosts"
        case .brave: return "BraveSoftware/Brave-Browser/NativeMessagingHosts"
        case .arc: return "Arc/User Data/NativeMessagingHosts"
        case .edge: return "Microsoft Edge/NativeMessagingHosts"
        }
    }
}

public struct NativeMessagingHostManifest: Codable, Sendable, Equatable {
    public let name: String
    public let description: String
    public let path: String
    public let type: String
    public let allowedOrigins: [String]

    enum CodingKeys: String, CodingKey {
        case name
        case description
        case path
        case type
        case allowedOrigins = "allowed_origins"
    }

    public init(
        name: String = NativeMessagingManifestInstaller.hostName,
        description: String = NativeMessagingManifestInstaller.defaultDescription,
        path: String,
        type: String = "stdio",
        allowedOrigins: [String]
    ) {
        self.name = name
        self.description = description
        self.path = path
        self.type = type
        self.allowedOrigins = allowedOrigins
    }
}

public enum NativeMessagingManifestError: Error, Sendable, Equatable {
    case invalidExtensionId(String)
    case emptyHostPath
    case missingApplicationSupportDirectory
}

public struct NativeMessagingManifestInstallResult: Sendable, Equatable {
    public let browser: NativeMessagingBrowser
    public let manifestURL: URL

    public init(browser: NativeMessagingBrowser, manifestURL: URL) {
        self.browser = browser
        self.manifestURL = manifestURL
    }
}

public enum NativeMessagingManifestInstaller {
    public static let hostName = "io.damao.realcoffee"
    public static let manifestFilename = "io.damao.realcoffee.json"
    public static let defaultDescription = "Real Coffee Vaultwarden Native Messaging Host"
    public static let fixedExtensionId = "docnifcdoocmdlcjdkplndedljbedjfo"
    public static let fixedAllowedOrigin = "chrome-extension://\(fixedExtensionId)/"

    public static func isValidExtensionId(_ extensionId: String) -> Bool {
        guard extensionId.count == 32 else {
            return false
        }
        return extensionId.unicodeScalars.allSatisfy { scalar in
            scalar >= "a" && scalar <= "p"
        }
    }

    public static func validateExtensionId(_ extensionId: String) throws -> String {
        let trimmed = extensionId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidExtensionId(trimmed) else {
            throw NativeMessagingManifestError.invalidExtensionId(extensionId)
        }
        return trimmed
    }

    public static func makeManifest(
        extensionId: String = fixedExtensionId,
        hostExecutablePath: String,
        description: String = defaultDescription
    ) throws -> NativeMessagingHostManifest {
        let validId = try validateExtensionId(extensionId)
        let trimmedPath = hostExecutablePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPath.isEmpty else {
            throw NativeMessagingManifestError.emptyHostPath
        }
        return NativeMessagingHostManifest(
            name: hostName,
            description: description,
            path: trimmedPath,
            type: "stdio",
            allowedOrigins: ["chrome-extension://\(validId)/"]
        )
    }

    public static func manifestURL(
        for browser: NativeMessagingBrowser,
        applicationSupportDirectory: URL? = nil,
        fileManager: FileManager = .default
    ) throws -> URL {
        let baseDir: URL
        if let applicationSupportDirectory {
            baseDir = applicationSupportDirectory
        } else {
            guard let resolved = try? fileManager.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: false
            ) else {
                throw NativeMessagingManifestError.missingApplicationSupportDirectory
            }
            baseDir = resolved
        }
        return baseDir
            .appendingPathComponent(browser.relativeNativeMessagingHostsDirectory, isDirectory: true)
            .appendingPathComponent(manifestFilename, isDirectory: false)
    }

    @discardableResult
    public static func installManifest(
        extensionId: String = fixedExtensionId,
        hostExecutablePath: String,
        browsers: [NativeMessagingBrowser] = NativeMessagingBrowser.supported,
        applicationSupportDirectory: URL? = nil,
        fileManager: FileManager = .default
    ) throws -> [NativeMessagingManifestInstallResult] {
        let manifest = try makeManifest(
            extensionId: extensionId,
            hostExecutablePath: hostExecutablePath
        )
        let data = try encodeManifestFile(manifest)

        var results: [NativeMessagingManifestInstallResult] = []
        for browser in browsers where browser.verifiedBundleIdentifier != nil {
            let fileURL = try manifestURL(
                for: browser,
                applicationSupportDirectory: applicationSupportDirectory,
                fileManager: fileManager
            )
            let dirURL = fileURL.deletingLastPathComponent()
            try fileManager.createDirectory(at: dirURL, withIntermediateDirectories: true)
            try data.write(to: fileURL, options: [.atomic])
            results.append(NativeMessagingManifestInstallResult(browser: browser, manifestURL: fileURL))
        }
        try removeStaleManifests(
            applicationSupportDirectory: applicationSupportDirectory,
            fileManager: fileManager
        )
        return results
    }

    @discardableResult
    public static func removeStaleManifests(
        applicationSupportDirectory: URL? = nil,
        fileManager: FileManager = .default
    ) throws -> [URL] {
        try removeManifests(
            browsers: NativeMessagingBrowser.unsupported,
            applicationSupportDirectory: applicationSupportDirectory,
            fileManager: fileManager
        )
    }

    @discardableResult
    public static func removeManifests(
        browsers: [NativeMessagingBrowser] = NativeMessagingBrowser.allCases,
        applicationSupportDirectory: URL? = nil,
        fileManager: FileManager = .default
    ) throws -> [URL] {
        var removed: [URL] = []
        for browser in browsers {
            let fileURL = try manifestURL(
                for: browser,
                applicationSupportDirectory: applicationSupportDirectory,
                fileManager: fileManager
            )
            if fileManager.fileExists(atPath: fileURL.path) {
                try fileManager.removeItem(at: fileURL)
                removed.append(fileURL)
            }
        }
        return removed
    }

    @discardableResult
    public static func migrateInstalledManifests(
        hostExecutablePath: String,
        applicationSupportDirectory: URL? = nil,
        fileManager: FileManager = .default
    ) throws -> [URL] {
        let currentPath = hostExecutablePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !currentPath.isEmpty else {
            throw NativeMessagingManifestError.emptyHostPath
        }
        let decoder = JSONDecoder()
        var rewritten: [URL] = []
        for browser in NativeMessagingBrowser.supported {
            let fileURL = try manifestURL(
                for: browser,
                applicationSupportDirectory: applicationSupportDirectory,
                fileManager: fileManager
            )
            guard let data = fileManager.contents(atPath: fileURL.path),
                  let installed = try? decoder.decode(NativeMessagingHostManifest.self, from: data),
                  installed.name == hostName,
                  installed.path != currentPath || installed.allowedOrigins != [fixedAllowedOrigin]
            else {
                continue
            }
            let migrated = NativeMessagingHostManifest(
                name: installed.name,
                description: installed.description,
                path: currentPath,
                type: installed.type,
                allowedOrigins: [fixedAllowedOrigin]
            )
            try encodeManifestFile(migrated).write(to: fileURL, options: [.atomic])
            rewritten.append(fileURL)
        }
        return rewritten
    }

    private static func encodeManifestFile(_ manifest: NativeMessagingHostManifest) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(manifest)
        data.append(0x0a)
        return data
    }

    public static func installedBrowsers(
        browsers: [NativeMessagingBrowser] = NativeMessagingBrowser.supported,
        applicationSupportDirectory: URL? = nil,
        fileManager: FileManager = .default
    ) throws -> [NativeMessagingBrowser] {
        var installed: [NativeMessagingBrowser] = []
        for browser in browsers {
            let fileURL = try manifestURL(
                for: browser,
                applicationSupportDirectory: applicationSupportDirectory,
                fileManager: fileManager
            )
            if fileManager.fileExists(atPath: fileURL.path) {
                installed.append(browser)
            }
        }
        return installed
    }

    public static func resolveBundledHostPath(
        bundle: Bundle = .main,
        fileManager: FileManager = .default
    ) -> String? {
        let rawCandidates: [String?] = [
            bundle.bundleURL
                .appendingPathComponent(
                    "Contents/Helpers/RealCoffeeNativeMessagingHost.app/Contents/MacOS/RealCoffeeNativeMessagingHost",
                    isDirectory: false
                ).path,
            bundle.bundleURL
                .appendingPathComponent("Contents/Helpers/RealCoffeeNativeMessagingHost", isDirectory: false)
                .path,
            bundle.bundleURL
                .appendingPathComponent("Contents/MacOS/RealCoffeeNativeMessagingHost", isDirectory: false)
                .path,
            bundle.url(forAuxiliaryExecutable: "RealCoffeeNativeMessagingHost")?.path,
        ]
        let candidates = rawCandidates.compactMap { $0 }

        for candidate in candidates {
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: candidate, isDirectory: &isDirectory),
               !isDirectory.boolValue,
               fileManager.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }
}
