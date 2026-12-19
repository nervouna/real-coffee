import RealCoffeeKit
import SwiftUI

struct iOSGeneratorView: View {
    @Bindable var store: VaultStore
    var clipboardBanner: ClipboardBannerController?
    @State private var viewModel: GeneratorViewModel
    var onInsert: ((String) -> Void)?
    @Environment(\.dismiss) private var dismiss

    init(
        store: VaultStore,
        clipboardBanner: ClipboardBannerController? = nil,
        defaults: UserDefaults = .standard,
        onInsert: ((String) -> Void)? = nil
    ) {
        self.store = store
        self.clipboardBanner = clipboardBanner
        self.onInsert = onInsert
        _viewModel = State(initialValue: GeneratorViewModel(defaults: defaults))
    }

    private var longestValueLength: Int {
        switch viewModel.mode {
        case .password:
            return GeneratorViewModel.lengthRange.upperBound
        case .passphrase:
            let words = GeneratorViewModel.wordCountRange.upperBound
            return words * 10 + (words - 1) + 8
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Mode", selection: $viewModel.mode) {
                        ForEach(GeneratorViewModel.Mode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: viewModel.mode) { _, _ in
                        viewModel.regenerate()
                    }
                }

                Section("Generated Output") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(alignment: .center, spacing: 10) {
                            GeneratorOutputText(
                                value: viewModel.generatedValue,
                                reservedLength: longestValueLength
                            )

                            Button {
                                viewModel.regenerate()
                            } label: {
                                Image(systemName: "arrow.clockwise")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Regenerate")
                        }

                        if let assessment = viewModel.assessment {
                            HStack {
                                StrengthBadge(strength: assessment.strength)
                                Spacer()
                                Text("\(viewModel.generatedValue.count) characters")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    Button {
                        if let clipboardBanner {
                            clipboardBanner.copySensitive(
                                viewModel.generatedValue,
                                label: viewModel.mode.title,
                                store: store
                            )
                        } else {
                            viewModel.copy(using: store)
                        }
                    } label: {
                        Label("Copy \(viewModel.mode.title)", systemImage: "doc.on.doc")
                    }
                    .disabled(viewModel.generatedValue.isEmpty)

                    if let onInsert {
                        Button("Use Password") {
                            onInsert(viewModel.generatedValue)
                            dismiss()
                        }
                        .fontWeight(.semibold)
                    }
                }

                if let errorMessage = viewModel.errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.callout)
                            .foregroundStyle(.red)
                    }
                }

                if viewModel.mode == .password {
                    passwordControls
                } else {
                    passphraseControls
                }
            }
            .navigationTitle("Generator")
            .navigationBarTitleDisplayMode(onInsert == nil ? .large : .inline)
            .toolbar {
                if onInsert != nil {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") {
                            dismiss()
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var passwordControls: some View {
        Section("Length") {
            Stepper("Length: \(viewModel.length)", value: $viewModel.length, in: 8...128)
                .accessibilityIdentifier("generatorLengthStepper")
            Slider(
                value: Binding(
                    get: { Double(viewModel.length) },
                    set: { viewModel.length = Int($0.rounded()) }
                ),
                in: 8...64,
                step: 1
            )
            .accessibilityIdentifier("generatorLengthSlider")
        }
        .onChange(of: viewModel.length) { _, _ in viewModel.regenerate() }

        Section("Character Sets") {
            classRow(
                title: "Uppercase (A-Z)",
                enabled: $viewModel.includeUppercase,
                minCount: $viewModel.minUppercase
            )
            classRow(
                title: "Lowercase (a-z)",
                enabled: $viewModel.includeLowercase,
                minCount: $viewModel.minLowercase
            )
            classRow(
                title: "Digits (0-9)",
                enabled: $viewModel.includeDigits,
                minCount: $viewModel.minDigits
            )
            classRow(
                title: "Symbols (!@#$%^&*)",
                enabled: $viewModel.includeSymbols,
                minCount: $viewModel.minSymbols
            )
            Toggle("Exclude ambiguous (0, O, 1, l, I)", isOn: $viewModel.excludeAmbiguous)
                .onChange(of: viewModel.excludeAmbiguous) { _, _ in viewModel.regenerate() }
        }
    }

    @ViewBuilder
    private func classRow(
        title: String,
        enabled: Binding<Bool>,
        minCount: Binding<Int>
    ) -> some View {
        Toggle(title, isOn: enabled)
            .onChange(of: enabled.wrappedValue) { _, _ in viewModel.regenerate() }
        if enabled.wrappedValue {
            Stepper("Minimum: \(minCount.wrappedValue)", value: minCount, in: 0...8)
                .monospacedDigit()
                .onChange(of: minCount.wrappedValue) { _, _ in viewModel.regenerate() }
        }
    }

    private var passphraseControls: some View {
        Section("Passphrase Options") {
            Stepper("Words: \(viewModel.wordCount)", value: $viewModel.wordCount, in: 3...20)
                .accessibilityIdentifier("generatorWordsStepper")
                .onChange(of: viewModel.wordCount) { _, _ in viewModel.regenerate() }

            Slider(
                value: Binding(
                    get: { Double(viewModel.wordCount) },
                    set: { viewModel.wordCount = Int($0.rounded()) }
                ),
                in: 3...16,
                step: 1
            )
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
    }
}

private struct GeneratorOutputText: View {
    let value: String
    let reservedLength: Int
    @State private var availableWidth: CGFloat = 0

    private static let font = Font.system(.title3, design: .monospaced)

    private var characterWidth: CGFloat {
        let size = UIFont.preferredFont(forTextStyle: .title3).pointSize
        let font = UIFont.monospacedSystemFont(ofSize: size, weight: .regular)
        return ("W" as NSString).size(withAttributes: [.font: font]).width
    }

    private var charactersPerLine: Int {
        max(1, Int(((availableWidth - 1) / characterWidth).rounded(.down)))
    }

    private func rows(of text: String) -> [String] {
        let characters = Array(text)
        let width = charactersPerLine
        return stride(from: 0, to: max(characters.count, 1), by: width).map {
            String(characters[$0..<min($0 + width, characters.count)])
        }
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            lines(rows(of: String(repeating: "W", count: reservedLength)))
                .hidden()
                .accessibilityHidden(true)
            lines(rows(of: value))
                .textSelection(.enabled)
        }
        .font(Self.font)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            GeometryReader { proxy in
                Color.clear
                    .onAppear { availableWidth = proxy.size.width }
                    .onChange(of: proxy.size.width) { _, width in availableWidth = width }
            }
        )
    }

    private func lines(_ rows: [String]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                Text(row.isEmpty ? " " : row)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
    }
}
