import RealCoffeeKit
import SwiftUI

struct iOSWatchtowerView: View {
    @Bindable var store: VaultStore
    @Bindable var splitViewModel: VaultSplitViewModel
    @Bindable var clipboardBanner: ClipboardBannerController

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let summary = WatchtowerAuditSummary.build(from: store.items, report: store.watchtowerReport)
        let groupCount = summary.reusedPasswordGroups.count
        NavigationStack {
            List {
                Section("Summary") {
                    WatchtowerOverview(summary: summary)
                }

                Section("Weak Passwords (\(summary.weakPasswords.count))") {
                    if summary.weakPasswords.isEmpty {
                        Text("No weak passwords detected.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(summary.weakPasswords, id: \.itemId) { finding in
                            NavigationLink(value: finding.itemId) {
                                weakFindingLayout {
                                    VStack(alignment: .leading, spacing: iOSLayout.textGap) {
                                        Text(finding.itemName)
                                            .fontWeight(.medium)
                                        Text(reasonsText(finding))
                                            .font(iOSLayout.statusCaption)
                                            .foregroundStyle(.secondary)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    StrengthBadge(strength: finding.assessment.strength)
                                        .fixedSize(horizontal: true, vertical: false)
                                }
                            }
                        }
                    }
                }

                Section("Reused Passwords (\(groupCount) \(groupCount == 1 ? "group" : "groups"))") {
                    if summary.reusedPasswordGroups.isEmpty {
                        Text("No reused passwords detected.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(summary.reusedPasswordGroups.enumerated()), id: \.offset) { index, group in
                            ForEach(group.items, id: \.itemId) { ref in
                                NavigationLink(value: ref.itemId) {
                                    VStack(alignment: .leading, spacing: iOSLayout.textGap) {
                                        Text(ref.itemName)
                                            .fontWeight(.medium)
                                        Text(
                                            ref.username.map { "Group \(index + 1): \($0)" }
                                                ?? "Group \(index + 1) (\(group.items.count) items)"
                                        )
                                        .font(iOSLayout.statusCaption)
                                        .foregroundStyle(.orange)
                                    }
                                }
                            }
                        }
                    }
                }

                Section("Missing TOTP / 2FA (\(summary.missingTwoFactor.count))") {
                    if summary.missingTwoFactor.isEmpty {
                        Text("All logins have TOTP or passkey configured.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(summary.missingTwoFactor, id: \.itemId) { ref in
                            NavigationLink(value: ref.itemId) {
                                VStack(alignment: .leading, spacing: iOSLayout.textGap) {
                                    Text(ref.itemName)
                                        .fontWeight(.medium)
                                    if let username = ref.username, !username.isEmpty {
                                        Text(username)
                                            .font(iOSLayout.statusCaption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }

                if !summary.expiringCredentials.isEmpty {
                    Section("Expiring credentials (\(summary.expiringCredentials.count))") {
                        ForEach(summary.expiringCredentials, id: \.item.itemId) { entry in
                            NavigationLink(value: entry.item.itemId) {
                                VStack(alignment: .leading, spacing: iOSLayout.textGap) {
                                    Text(entry.item.itemName)
                                        .fontWeight(.medium)
                                    Text(expiringCredentialRowText(expiry: entry.expiry))
                                        .font(iOSLayout.statusCaption)
                                        .foregroundStyle(.red)
                                }
                            }
                        }
                    }
                }

                Section("Old Passwords (\(summary.oldPasswords.count))") {
                    if summary.oldPasswords.isEmpty {
                        Text("No passwords at least \(WatchtowerAuditSummary.oldPasswordThresholdDays) days old.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(summary.oldPasswords) { finding in
                            NavigationLink(value: finding.itemId) {
                                VStack(alignment: .leading, spacing: iOSLayout.textGap) {
                                    Text(finding.itemName)
                                        .fontWeight(.medium)
                                    Text("Last updated \(finding.ageDays) days ago")
                                        .font(iOSLayout.statusCaption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }

                Section("Unsecured HTTP Websites (\(summary.httpFindings.count))") {
                    if summary.httpFindings.isEmpty {
                        Text("No unsecured HTTP URLs found.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(summary.httpFindings) { finding in
                            NavigationLink(value: finding.itemId) {
                                VStack(alignment: .leading, spacing: iOSLayout.textGap) {
                                    Text(finding.itemName)
                                        .fontWeight(.medium)
                                    Text(finding.urls.joined(separator: ", "))
                                        .font(iOSLayout.statusCaption)
                                        .foregroundStyle(.red)
                                        .lineLimit(1)
                                }
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .listSectionSpacing(iOSLayout.contentInset)
            .navigationTitle("Watchtower")
            .navigationDestination(for: String.self) { itemId in
                iOSItemDetailContainerView(
                    store: store,
                    splitViewModel: splitViewModel,
                    clipboardBanner: clipboardBanner,
                    itemId: itemId
                )
            }
        }
    }

    private var weakFindingLayout: AnyLayout {
        dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: iOSLayout.labelGap))
            : AnyLayout(HStackLayout(spacing: iOSLayout.controlGap))
    }

    private func reasonsText(_ finding: FfiWeakPasswordFinding) -> String {
        let labels = finding.assessment.reasons.map { reason -> String in
            switch reason {
            case .empty: return "Empty"
            case .tooShort: return "Too short"
            case .commonPassword: return "Common password"
            case .lowEntropy: return "Low entropy"
            case .repeatedOrSequential: return "Repeated/sequential"
            }
        }
        let prefix = finding.username.map { "\($0) - " } ?? ""
        return prefix + (labels.isEmpty ? "Weak password" : labels.joined(separator: ", "))
    }
}
