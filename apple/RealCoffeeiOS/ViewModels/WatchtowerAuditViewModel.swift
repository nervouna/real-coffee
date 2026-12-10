import Foundation
import RealCoffeeKit

struct WatchtowerHttpFinding: Identifiable, Equatable, Sendable {
    var id: String { itemId }
    let itemId: String
    let itemName: String
    let username: String?
    let urls: [String]
}

struct WatchtowerOldPasswordFinding: Identifiable, Equatable, Sendable {
    var id: String { itemId }
    let itemId: String
    let itemName: String
    let username: String?
    let ageDays: Int
}

struct WatchtowerAuditSummary: Equatable, Sendable {
    static let oldPasswordThresholdDays = 365

    let totalLogins: UInt64
    let weakPasswords: [FfiWeakPasswordFinding]
    let reusedPasswordGroups: [FfiReusedPasswordGroup]
    let reusedItemCount: UInt64
    let missingTwoFactor: [FfiWatchtowerItemRef]
    let expiringCredentials: [FfiExpiringCredential]
    let oldPasswords: [WatchtowerOldPasswordFinding]
    let httpFindings: [WatchtowerHttpFinding]

    var totalAffectedItemCount: Int {
        var ids = Set<String>()
        for finding in weakPasswords {
            ids.insert(finding.itemId)
        }
        for group in reusedPasswordGroups {
            for item in group.items {
                ids.insert(item.itemId)
            }
        }
        for missing in missingTwoFactor {
            ids.insert(missing.itemId)
        }
        for expiring in expiringCredentials {
            ids.insert(expiring.item.itemId)
        }
        for old in oldPasswords {
            ids.insert(old.itemId)
        }
        for http in httpFindings {
            ids.insert(http.itemId)
        }
        return ids.count
    }

    static func build(
        from items: [FfiVaultItem],
        report: FfiWatchtowerReport?,
        now: Date = .now
    ) -> WatchtowerAuditSummary {
        let resolvedReport = report ?? RealCoffeeCore.analyzeVault(items)
        var oldPasswords: [WatchtowerOldPasswordFinding] = []
        var httpFindings: [WatchtowerHttpFinding] = []

        for item in items where item.deletedDate == nil && item.cipherType == .login {
            guard let login = item.login else {
                continue
            }

            if let password = login.password, !password.isEmpty,
               let dateString = login.passwordRevisionDate ?? item.revisionDate,
               let parsedDate = parseIso8601Date(dateString) {
                let ageDays = Int(now.timeIntervalSince(parsedDate) / 86_400)
                if ageDays >= oldPasswordThresholdDays {
                    oldPasswords.append(
                        WatchtowerOldPasswordFinding(
                            itemId: item.id,
                            itemName: item.name,
                            username: login.username,
                            ageDays: ageDays
                        )
                    )
                }
            }

            let insecureUrls = login.uris.compactMap { entry -> String? in
                guard let raw = entry.uri?.trimmingCharacters(in: .whitespacesAndNewlines),
                      raw.lowercased().hasPrefix("http://"),
                      !isLoopbackUrl(raw)
                else {
                    return nil
                }
                return raw
            }
            if !insecureUrls.isEmpty {
                httpFindings.append(
                    WatchtowerHttpFinding(
                        itemId: item.id,
                        itemName: item.name,
                        username: login.username,
                        urls: insecureUrls
                    )
                )
            }
        }

        oldPasswords.sort { $0.ageDays > $1.ageDays }
        httpFindings.sort { $0.itemName.localizedCaseInsensitiveCompare($1.itemName) == .orderedAscending }

        return WatchtowerAuditSummary(
            totalLogins: resolvedReport.totalLogins,
            weakPasswords: resolvedReport.weakPasswords,
            reusedPasswordGroups: resolvedReport.reusedPasswordGroups,
            reusedItemCount: resolvedReport.reusedItemCount,
            missingTwoFactor: resolvedReport.missingTwoFactor,
            expiringCredentials: resolvedReport.expiringCredentials,
            oldPasswords: oldPasswords,
            httpFindings: httpFindings
        )
    }

    private static func parseIso8601Date(_ raw: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let parsed = fractional.date(from: raw) {
            return parsed
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: raw)
    }

    private static func isLoopbackUrl(_ raw: String) -> Bool {
        guard let host = URLComponents(string: raw)?.host?.lowercased() else {
            return false
        }
        return host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]"
    }
}
