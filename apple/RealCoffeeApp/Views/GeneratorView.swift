import RealCoffeeKit
import SwiftUI

struct GeneratorView: View {
    @Bindable var store: VaultStore
    @State private var viewModel: GeneratorViewModel
    private let insertTitle: LocalizedStringKey
    private let canUseValue: @MainActor () -> Bool
    private let onInsert: ((String) -> Void)?
    @Environment(\.dismiss) private var dismiss

    init(
        store: VaultStore,
        defaults: UserDefaults = .standard,
        insertTitle: LocalizedStringKey = "Use Password",
        canUseValue: @escaping @MainActor () -> Bool = { true },
        onInsert: ((String) -> Void)? = nil
    ) {
        self.store = store
        self.insertTitle = insertTitle
        self.canUseValue = canUseValue
        self.onInsert = onInsert
        _viewModel = State(initialValue: GeneratorViewModel(defaults: defaults))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Generator")
                    .font(.title2.weight(.semibold))
                Spacer()
                Picker("Mode", selection: $viewModel.mode) {
                    ForEach(GeneratorViewModel.Mode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .labelsHidden()
                .accessibilityLabel("Mode")
                .pickerStyle(.segmented)
                .frame(width: 210)
                .onChange(of: viewModel.mode) { _, _ in
                    viewModel.regenerate()
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center, spacing: 10) {
                    Text(viewModel.displayValue)
                        .font(.system(.title3, design: .monospaced))
                        .lineLimit(3, reservesSpace: true)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Button {
                        viewModel.regenerate()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .help("Regenerate")
                }
                .padding(12)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
                )

                if let assessment = viewModel.assessment {
                    HStack {
                        StrengthBadge(strength: assessment.strength)
                        Spacer()
                        if viewModel.mode == .passphrase {
                            Text("\(viewModel.generatedValue.count) characters")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            if let errorMessage = viewModel.errorMessage {
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(.red)
            }

            ZStack(alignment: .top) {
                passwordControls
                    .modifier(ModeVisibility(isActive: viewModel.mode == .password))
                passphraseControls
                    .modifier(ModeVisibility(isActive: viewModel.mode == .passphrase))
            }

            HStack {
                Button("Close") {
                    dismiss()
                }
                .keyboardShortcut(onInsert == nil ? nil : .cancelAction)
                Spacer()
                Button {
                    guard canUseValue() else { return }
                    viewModel.copy(using: store)
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                }
                if let onInsert {
                    Button(insertTitle) {
                        guard canUseValue(), !viewModel.generatedValue.isEmpty, viewModel.errorMessage == nil else { return }
                        onInsert(viewModel.generatedValue)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(viewModel.generatedValue.isEmpty || viewModel.errorMessage != nil)
                }
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private var passwordControls: some View {
        controlGroup {
            sliderRow(
                title: "Length",
                value: $viewModel.length,
                range: GeneratorViewModel.lengthRange
            )
            .onChange(of: viewModel.length) { _, _ in viewModel.regenerate() }

            Divider()
            classRow(
                title: "Uppercase (A-Z)",
                enabled: $viewModel.includeUppercase,
                minCount: $viewModel.minUppercase,
                range: viewModel.minimumRange(for: .uppercase)
            )
            Divider()
            classRow(
                title: "Lowercase (a-z)",
                enabled: $viewModel.includeLowercase,
                minCount: $viewModel.minLowercase,
                range: viewModel.minimumRange(for: .lowercase)
            )
            Divider()
            classRow(
                title: "Digits (0-9)",
                enabled: $viewModel.includeDigits,
                minCount: $viewModel.minDigits,
                range: viewModel.minimumRange(for: .digits)
            )
            Divider()
            classRow(
                title: "Symbols (!@#$%^&*)",
                enabled: $viewModel.includeSymbols,
                minCount: $viewModel.minSymbols,
                range: viewModel.minimumRange(for: .symbols)
            )
            Divider()
            row {
                Toggle("Exclude ambiguous characters (0, O, 1, l, I)", isOn: $viewModel.excludeAmbiguous)
                    .onChange(of: viewModel.excludeAmbiguous) { _, _ in viewModel.regenerate() }
            }
        }
    }

    private func classRow(
        title: String,
        enabled: Binding<Bool>,
        minCount: Binding<Int>,
        range: ClosedRange<Int>
    ) -> some View {
        row {
            Toggle(title, isOn: enabled)
                .onChange(of: enabled.wrappedValue) { _, _ in viewModel.regenerate() }
            Spacer()
            Stepper("Min \(minCount.wrappedValue)", value: minCount, in: range)
                .monospacedDigit()
                .disabled(!enabled.wrappedValue)
                .onChange(of: minCount.wrappedValue) { _, _ in viewModel.regenerate() }
        }
    }

    private func sliderRow(title: String, value: Binding<Int>, range: ClosedRange<Int>) -> some View {
        row {
            Text(title)
            Spacer()
            Slider(
                value: Binding(
                    get: { Double(value.wrappedValue) },
                    set: { value.wrappedValue = Int($0.rounded()) }
                ),
                in: Double(range.lowerBound)...Double(range.upperBound)
            )
            .labelsHidden()
            .frame(width: 160)
            Text("\(value.wrappedValue)")
                .monospacedDigit()
                .frame(width: 30, alignment: .trailing)
            Stepper("", value: value, in: range)
                .labelsHidden()
        }
    }

    private func row(@ViewBuilder content: () -> some View) -> some View {
        HStack(spacing: 8, content: content)
            .frame(minHeight: 22)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
    }

    private func controlGroup(@ViewBuilder content: () -> some View) -> some View {
        VStack(spacing: 0, content: content)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
            )
    }

    private var passphraseControls: some View {
        controlGroup {
            sliderRow(
                title: "Words",
                value: $viewModel.wordCount,
                range: GeneratorViewModel.wordCountRange
            )
            .onChange(of: viewModel.wordCount) { _, _ in viewModel.regenerate() }

            Divider()
            row {
                Picker("Separator", selection: $viewModel.separator) {
                    Text("Hyphen (-)").tag("-")
                    Text("Period (.)").tag(".")
                    Text("Underscore (_)").tag("_")
                    Text("Space ( )").tag(" ")
                }
                .onChange(of: viewModel.separator) { _, _ in viewModel.regenerate() }
            }
            Divider()
            row {
                Toggle("Capitalize words", isOn: $viewModel.capitalize)
                    .onChange(of: viewModel.capitalize) { _, _ in viewModel.regenerate() }
                Spacer()
            }
            Divider()
            row {
                Toggle("Include a number", isOn: $viewModel.includeNumber)
                    .onChange(of: viewModel.includeNumber) { _, _ in viewModel.regenerate() }
                Spacer()
            }
        }
    }
}

private struct ModeVisibility: ViewModifier {
    let isActive: Bool

    func body(content: Content) -> some View {
        content
            .opacity(isActive ? 1 : 0)
            .disabled(!isActive)
            .accessibilityHidden(!isActive)
    }
}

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
