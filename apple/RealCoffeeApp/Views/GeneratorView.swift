import RealCoffeeKit
import SwiftUI

struct GeneratorView: View {
    @Bindable var store: VaultStore
    @State private var viewModel: GeneratorViewModel
    var onInsert: ((String) -> Void)?
    @Environment(\.dismiss) private var dismiss

    init(
        store: VaultStore,
        defaults: UserDefaults = .standard,
        onInsert: ((String) -> Void)? = nil
    ) {
        self.store = store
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
                        .lineLimit(3)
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

            GroupBox {
                if viewModel.mode == .password {
                    passwordControls
                } else {
                    passphraseControls
                }
            }

            HStack {
                Button("Close") {
                    dismiss()
                }
                Spacer()
                Button {
                    viewModel.copy(using: store)
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                }
                if let onInsert {
                    Button("Use Password") {
                        onInsert(viewModel.generatedValue)
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private var passwordControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Length: \(viewModel.length)")
                Slider(
                    value: Binding(
                        get: { Double(viewModel.length) },
                        set: { viewModel.length = Int($0.rounded()) }
                    ),
                    in: Double(GeneratorViewModel.lengthRange.lowerBound)...Double(GeneratorViewModel.lengthRange.upperBound)
                )
                Stepper("", value: $viewModel.length, in: GeneratorViewModel.lengthRange)
                    .labelsHidden()
            }
            .onChange(of: viewModel.length) { _, _ in viewModel.regenerate() }

            classRow(
                title: "Uppercase (A-Z)",
                enabled: $viewModel.includeUppercase,
                minCount: $viewModel.minUppercase,
                range: viewModel.minimumRange(for: .uppercase)
            )
            classRow(
                title: "Lowercase (a-z)",
                enabled: $viewModel.includeLowercase,
                minCount: $viewModel.minLowercase,
                range: viewModel.minimumRange(for: .lowercase)
            )
            classRow(
                title: "Digits (0-9)",
                enabled: $viewModel.includeDigits,
                minCount: $viewModel.minDigits,
                range: viewModel.minimumRange(for: .digits)
            )
            classRow(
                title: "Symbols (!@#$%^&*)",
                enabled: $viewModel.includeSymbols,
                minCount: $viewModel.minSymbols,
                range: viewModel.minimumRange(for: .symbols)
            )

            Toggle("Exclude ambiguous characters (0, O, 1, l, I)", isOn: $viewModel.excludeAmbiguous)
                .onChange(of: viewModel.excludeAmbiguous) { _, _ in viewModel.regenerate() }
        }
        .padding(6)
    }

    private func classRow(
        title: String,
        enabled: Binding<Bool>,
        minCount: Binding<Int>,
        range: ClosedRange<Int>
    ) -> some View {
        HStack {
            Toggle(title, isOn: enabled)
                .onChange(of: enabled.wrappedValue) { _, _ in viewModel.regenerate() }
            Spacer()
            if enabled.wrappedValue {
                Stepper("Min \(minCount.wrappedValue)", value: minCount, in: range)
                    .monospacedDigit()
                    .onChange(of: minCount.wrappedValue) { _, _ in viewModel.regenerate() }
            }
        }
    }

    private var passphraseControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Words: \(viewModel.wordCount)")
                Slider(
                    value: Binding(
                        get: { Double(viewModel.wordCount) },
                        set: { viewModel.wordCount = Int($0.rounded()) }
                    ),
                    in: Double(GeneratorViewModel.wordCountRange.lowerBound)...Double(GeneratorViewModel.wordCountRange.upperBound)
                )
                Stepper("", value: $viewModel.wordCount, in: GeneratorViewModel.wordCountRange)
                    .labelsHidden()
            }
            .onChange(of: viewModel.wordCount) { _, _ in viewModel.regenerate() }

            Picker("Separator", selection: $viewModel.separator) {
                Text("Hyphen (-)").tag("-")
                Text("Period (.)").tag(".")
                Text("Underscore (_)").tag("_")
                Text("Space ( )").tag(" ")
            }
            .onChange(of: viewModel.separator) { _, _ in viewModel.regenerate() }

            Toggle("Capitalize words", isOn: $viewModel.capitalize)
                .onChange(of: viewModel.capitalize) { _, _ in viewModel.regenerate() }

            Toggle("Include a number", isOn: $viewModel.includeNumber)
                .onChange(of: viewModel.includeNumber) { _, _ in viewModel.regenerate() }
        }
        .padding(6)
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
