import RealCoffeeKit
import SwiftUI

struct WatchtowerView: View {
    let menu: VaultMenuContext

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Watchtower")
                            .font(.largeTitle.weight(.semibold))
                        NativeLabel(
                            text: "Local security audit of decrypted logins", style: .subheadline,
                            secondary: true, wraps: true
                        )
                    }
                    Spacer()
                }

                if let report = menu.store.watchtowerReport {
                    summaryGrid(report: report)
                    weakPasswordsSection(report.weakPasswords)
                    reusedPasswordsSection(report.reusedPasswordGroups)
                    missingTwoFactorSection(report.missingTwoFactor)
                    if !report.expiringCredentials.isEmpty {
                        expiringCredentialsSection(report.expiringCredentials)
                    }
                } else {
                    ContentUnavailableView(
                        "No Audit Data",
                        systemImage: "shield.slash",
                        description: Text("Unlock your vault to analyze password health.")
                    )
                }
            }
            .padding(24)
            .background {
                if menu.ownsSelection {
                    VaultScrollMarker(viewport: menu.model.navigation.viewport, rows: nil)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func summaryGrid(report: FfiWatchtowerReport) -> some View {
        LazyVGrid(
            columns: [
                GridItem(.flexible(), spacing: 12),
                GridItem(.flexible(), spacing: 12),
                GridItem(.flexible(), spacing: 12),
                GridItem(.flexible(), spacing: 12),
            ],
            spacing: 12
        ) {
            metricCard(title: "Logins", value: Int(report.totalLogins), tint: .blue)
            metricCard(
                title: "Weak Passwords",
                value: report.weakPasswords.count,
                tint: report.weakPasswords.isEmpty ? .green : .red
            )
            metricCard(
                title: "Reused Passwords",
                value: Int(report.reusedItemCount),
                tint: report.reusedItemCount == 0 ? .green : .orange
            )
            metricCard(
                title: "Missing 2FA",
                value: report.missingTwoFactor.count,
                tint: report.missingTwoFactor.isEmpty ? .green : .yellow
            )
        }
    }

    private func metricCard(title: String, value: Int, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(value)")
                .font(.system(size: 28, weight: .semibold, design: .rounded))
                .foregroundStyle(tint)
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder
    private func weakPasswordsSection(_ findings: [FfiWeakPasswordFinding]) -> some View {
        GroupBox("Weak Passwords (\(findings.count))") {
            if findings.isEmpty {
                Text("No weak passwords detected.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            } else {
                VStack(spacing: 4) {
                    ForEach(findings, id: \.itemId) { finding in
                        Button(action: menu.watchtowerAction(for: finding.itemId)) {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(finding.itemName)
                                        .fontWeight(.medium)
                                    Text(reasonsText(finding))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                StrengthBadge(strength: finding.assessment.strength)
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, 6)
                            .padding(.horizontal, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func reusedPasswordsSection(_ groups: [FfiReusedPasswordGroup]) -> some View {
        GroupBox("Reused Password Groups (\(groups.count))") {
            if groups.isEmpty {
                Text("No reused passwords detected.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(groups.enumerated()), id: \.offset) { index, group in
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Shared Group \(index + 1) (\(group.items.count) items)")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.orange)
                            ForEach(group.items, id: \.itemId) { ref in
                                itemRefRow(ref)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
                .padding(4)
            }
        }
    }

    @ViewBuilder
    private func missingTwoFactorSection(_ items: [FfiWatchtowerItemRef]) -> some View {
        GroupBox("Missing TOTP / 2FA (\(items.count))") {
            if items.isEmpty {
                Text("All logins have TOTP configured.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            } else {
                VStack(spacing: 4) {
                    ForEach(items, id: \.itemId) { ref in
                        itemRefRow(ref)
                    }
                }
            }
        }
    }

    private func expiringCredentialsSection(_ entries: [FfiExpiringCredential]) -> some View {
        GroupBox("Expiring credentials (\(entries.count))") {
            VStack(spacing: 4) {
                ForEach(entries, id: \.item.itemId) { entry in
                    Button(action: menu.watchtowerAction(for: entry.item.itemId)) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.item.itemName)
                                    .fontWeight(.medium)
                                Text(expiringCredentialRowText(expiry: entry.expiry))
                                    .font(.caption)
                                    .foregroundStyle(.red)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 6)
                        .padding(.horizontal, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func itemRefRow(_ ref: FfiWatchtowerItemRef) -> some View {
        Button(action: menu.watchtowerAction(for: ref.itemId)) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(ref.itemName)
                        .fontWeight(.medium)
                    if let username = ref.username, !username.isEmpty {
                        Text(username)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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
