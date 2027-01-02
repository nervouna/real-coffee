import RealCoffeeKit
import SwiftUI

struct StrengthBadge: View {
    let strength: FfiPasswordStrength

    var body: some View {
        Text(label)
            .font(iOSLayout.statusCaption.weight(.semibold))
            .padding(.horizontal, iOSLayout.controlGap)
            .padding(.vertical, iOSLayout.badgeVerticalInset)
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

struct ClipboardCountdownBanner: ViewModifier {
    let store: VaultStore
    let controller: ClipboardBannerController
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    func body(content: Content) -> some View {
        VStack(spacing: .zero) {
            content
            if controller.isVisible, let label = controller.copiedLabel {
                TimelineView(.periodic(from: .now, by: 1.0)) { context in
                    confirmation(label: label, remaining: controller.remainingSeconds(at: context.date))
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, iOSLayout.contentInset)
                .padding(.bottom, iOSLayout.controlGap)
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: controller.isVisible)
    }

    private func confirmation(label: String, remaining: Int?) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .trailing, spacing: iOSLayout.controlGap))
            : AnyLayout(HStackLayout(spacing: iOSLayout.controlGap))
        return layout {
            HStack(spacing: iOSLayout.controlGap) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: iOSLayout.textGap) {
                    let name = label.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                    let message = Text("\(label) copied")
                    ViewThatFits(in: .horizontal) {
                        Text("\(name) copied")
                            .lineLimit(1)
                            .accessibilityLabel(message)
                        Text("Copied: \(name)")
                            .lineLimit(2)
                            .accessibilityLabel(message)
                    }
                    .font(.subheadline.weight(.semibold))
                    if let remaining {
                        Text("Clipboard clears in \(remaining)s")
                            .font(iOSLayout.statusCaption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Copied to clipboard")
                            .font(iOSLayout.statusCaption)
                            .foregroundStyle(.secondary)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: iOSLayout.controlGap) {
                if remaining != nil {
                    Button {
                        controller.clearClipboardNow(store: store)
                    } label: {
                        Text("Clear")
                            .padding(.horizontal, iOSLayout.controlGap)
                            .padding(.vertical, iOSLayout.labelGap)
                            .background(.quaternary, in: Capsule())
                            .frame(minWidth: iOSLayout.minimumControlHeight, minHeight: iOSLayout.minimumControlHeight)
                            .contentShape(Rectangle())
                    }
                }

                Button {
                    controller.dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .frame(minWidth: iOSLayout.minimumControlHeight, minHeight: iOSLayout.minimumControlHeight)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Dismiss copy confirmation")
            }
            .buttonStyle(.borderless)
            .font(iOSLayout.statusCaption.weight(.semibold))
            .fixedSize()
        }
        .padding(iOSLayout.bannerInsets)
        .background(.ultraThickMaterial, in: RoundedRectangle(cornerRadius: iOSLayout.bannerRadius))
        .overlay(
            RoundedRectangle(cornerRadius: iOSLayout.bannerRadius)
                .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("clipboardConfirmation")
    }
}
