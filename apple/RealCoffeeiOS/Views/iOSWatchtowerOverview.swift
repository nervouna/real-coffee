import SwiftUI

struct WatchtowerOverview: View {
    struct Metric {
        let title: String
        let label: String
        let value: String
    }

    let metrics: [Metric]
    @ScaledMetric(relativeTo: .caption) private var columnWidth = iOSLayout.watchtowerColumnWidth

    init(summary: WatchtowerAuditSummary) {
        let days = WatchtowerAuditSummary.oldPasswordThresholdDays
        metrics = [
            Metric(title: "Logins", label: "Total Logins", value: String(summary.totalLogins)),
            Metric(title: "Weak", label: "Weak Passwords", value: String(summary.weakPasswords.count)),
            Metric(title: "Reused", label: "Logins with Reused Passwords", value: String(summary.reusedItemCount)),
            Metric(title: "Missing 2FA", label: "Missing 2FA", value: String(summary.missingTwoFactor.count)),
            Metric(
                title: "≥ \(days) days", label: "Passwords at least \(days) days old", value: String(summary.oldPasswords.count)
            ),
            Metric(title: "HTTP sites", label: "Unsecured HTTP Sites", value: String(summary.httpFindings.count)),
        ]
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            grid(columns: 3)
            grid(columns: 2)
            grid(columns: 1)
        }
        .padding(.vertical, iOSLayout.labelGap)
        .accessibilityElement(children: .contain)
    }

    private func grid(columns: Int) -> some View {
        Grid(horizontalSpacing: iOSLayout.controlGap, verticalSpacing: iOSLayout.contentInset) {
            ForEach(0..<(metrics.count / columns), id: \.self) { row in
                GridRow(alignment: .top) {
                    ForEach(0..<columns, id: \.self) { column in
                        let metric = metrics[row * columns + column]
                        VStack(spacing: iOSLayout.textGap) {
                            Text(metric.value)
                                .font(.system(.title2, design: .rounded).weight(.bold).monospacedDigit())
                            Text(metric.title)
                                .font(iOSLayout.statusCaption)
                                .foregroundStyle(.secondary)
                        }
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(minWidth: columns == 1 ? nil : columnWidth, maxWidth: .infinity)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(Text(metric.label))
                        .accessibilityValue(Text(metric.value))
                        .accessibilityAddTraits(.isStaticText)
                    }
                }
            }
        }
    }
}
