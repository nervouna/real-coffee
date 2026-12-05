import RealCoffeeKit
import SwiftUI

struct StrengthBadge: View {
    let strength: FfiPasswordStrength

    var body: some View {
        Text(label)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.16), in: Capsule())
            .foregroundStyle(color)
    }

    private var label: String {
        switch strength {
        case .veryWeak: return "Very Weak"
        case .weak: return "Weak"
        case .fair: return "Fair"
        case .strong: return "Strong"
        case .veryStrong: return "Very Strong"
        }
    }

    private var color: Color {
        switch strength {
        case .veryWeak, .weak: return .red
        case .fair: return .orange
        case .strong: return .green
        case .veryStrong: return .mint
        }
    }
}

struct ClipboardCountdownBanner: View {
    @Bindable var store: VaultStore
    @Bindable var controller: ClipboardBannerController

    var body: some View {
        if controller.isVisible, let label = controller.copiedLabel {
            TimelineView(.periodic(from: .now, by: 1.0)) { context in
                let remaining = controller.remainingSeconds(at: context.date)
                HStack(spacing: 12) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(label) copied")
                            .font(.subheadline.weight(.semibold))
                        if let remaining {
                            Text("Clipboard clears in \(remaining)s")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        } else {
                            Text("Copied to clipboard")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Spacer()

                    if remaining != nil {
                        Button("Clear") {
                            controller.clearClipboardNow(store: store)
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    Button {
                        controller.dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.borderless)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(.ultraThickMaterial, in: RoundedRectangle(cornerRadius: 14))
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}
