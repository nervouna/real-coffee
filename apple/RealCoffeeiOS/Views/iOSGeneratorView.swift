import RealCoffeeKit
import SwiftUI

struct iOSGeneratorView: View {
    @Bindable var store: VaultStore
    var clipboardBanner: ClipboardBannerController?
    @State private var viewModel: GeneratorViewModel
    @ScaledMetric(relativeTo: .title3) private var outputFontSize = iOSLayout.generatorOutputFontSize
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
        let model = GeneratorViewModel(defaults: defaults)
        model.prepareCounts()
        _viewModel = State(initialValue: model)
    }

    private var longestValueLength: Int {
        switch viewModel.mode {
        case .password:
            return GeneratorViewModel.lengthRange.upperBound
        case .passphrase:
            let words = GeneratorViewModel.wordCountRange.upperBound
            let longestWordLength = 9
            let separators = words - 1
            let extraDigit = 1
            return words * longestWordLength + separators + extraDigit
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: iOSLayout.generatorSectionGap) {
                Picker("Mode", selection: $viewModel.mode) {
                    ForEach(GeneratorViewModel.Mode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .onChange(of: viewModel.mode) { _, _ in viewModel.regenerate() }

                outputCard
                    .padding(.horizontal)

                Form {
                    if let errorMessage = viewModel.errorMessage {
                        Text(errorMessage)
                            .font(.callout)
                            .foregroundStyle(.red)
                    }
                    if viewModel.mode == .password {
                        passwordControls
                    } else {
                        passphraseControls
                    }
                }
                .contentMargins(.top, CGFloat.zero, for: .scrollContent)
                .listSectionSpacing(iOSLayout.controlInset)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("Generator")
            .navigationBarTitleDisplayMode(.inline)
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

    private var outputCard: some View {
        VStack(alignment: .leading, spacing: iOSLayout.generatorContentGap) {
            HStack {
                Text("Generated Output")
                Spacer()
                if let assessment = viewModel.assessment {
                    Text("\(viewModel.generatedValue.count) characters")
                    StrengthBadge(strength: assessment.strength)
                }
            }
            .font(iOSLayout.statusCaption)
            .foregroundStyle(.secondary)

            GeneratorOutputText(
                value: viewModel.generatedValue,
                reservedLength: longestValueLength,
                font: .monospacedSystemFont(ofSize: outputFontSize, weight: .regular)
            )
            .fixedSize(horizontal: false, vertical: true)

            HStack {
                Button {
                    viewModel.regenerate()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .frame(width: iOSLayout.minimumControlHeight, height: iOSLayout.minimumControlHeight)
                }
                .accessibilityLabel("Regenerate")

                Spacer()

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
        }
        .padding(.horizontal, iOSLayout.contentInset)
        .padding(.vertical, iOSLayout.controlGap)
        .background(
            Color(uiColor: .secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: iOSLayout.generatorOutputRadius)
        )
    }

    private var passwordControls: some View {
        Section {
            numberRow(
                "Length",
                value: Binding(get: { viewModel.length }, set: { viewModel.setPasswordLength($0) }),
                range: GeneratorViewModel.lengthRange
            )
            classRow("Uppercase (A-Z)", group: .uppercase)
            classRow("Lowercase (a-z)", group: .lowercase)
            classRow("Digits (0-9)", group: .digits)
            classRow("Symbols (!@#$%^&*)", group: .symbols)
            Toggle("Exclude ambiguous (0, O, 1, l, I)", isOn: $viewModel.excludeAmbiguous)
        }
        .onChange(of: viewModel.passwordOptions()) { _, _ in viewModel.regenerate() }
    }

    private func numberRow(_ title: String, value: Binding<Int>, range: ClosedRange<Int>) -> some View {
        HStack {
            Text(title)
            Slider(
                value: Binding(
                    get: { Double(value.wrappedValue) },
                    set: { value.wrappedValue = Int($0.rounded()) }
                ),
                in: Double(range.lowerBound)...Double(range.upperBound),
                step: 1
            )
            .accessibilityLabel(title)
            .accessibilityValue(String(value.wrappedValue))
            .accessibilityIdentifier("generator\(title)Slider")
            Text(String(value.wrappedValue))
                .monospacedDigit()
                .frame(minWidth: iOSLayout.generatorReadoutWidth, alignment: .trailing)
                .accessibilityIdentifier("generator\(title)Value")
        }
    }

    private func classRow(_ title: String, group: GeneratorViewModel.CharacterClass) -> some View {
        let count = viewModel.count(for: group)
        let selection = Binding(
            get: { viewModel.count(for: group) },
            set: { viewModel.setCount($0, for: group) }
        )
        let state = count == 0 ? "Off" : "At least \(count)"
        return VStack(alignment: .leading, spacing: .zero) {
            Stepper(value: selection, in: viewModel.countRange(for: group)) {
                Text(title)
                    .foregroundStyle(count == 0 ? .secondary : .primary)
            }
            .accessibilityValue(state)
            Text(state)
                .font(iOSLayout.statusCaption.monospacedDigit())
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
        .listRowInsets(iOSLayout.generatorStepperInsets)
    }

    private var passphraseControls: some View {
        Section {
            numberRow("Words", value: $viewModel.wordCount, range: GeneratorViewModel.wordCountRange)

            Picker("Separator", selection: $viewModel.separator) {
                Text("Hyphen (-)").tag("-")
                Text("Period (.)").tag(".")
                Text("Underscore (_)").tag("_")
                Text("Space ( )").tag(" ")
            }

            Toggle("Capitalize words", isOn: $viewModel.capitalize)

            Toggle("Include a number", isOn: $viewModel.includeNumber)
        }
        .onChange(of: viewModel.passphraseOptions()) { _, _ in viewModel.regenerate() }
    }
}

private struct GeneratorOutputText: UIViewRepresentable {
    let value: String
    let reservedLength: Int
    let font: UIFont

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = .zero
        view.accessibilityIdentifier = "generatorOutput"
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        if view.text != value {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byCharWrapping
            view.attributedText = NSAttributedString(
                string: value,
                attributes: [.font: font, .foregroundColor: UIColor.label, .paragraphStyle: paragraph]
            )
        }
        if view.font != font {
            view.font = font
            view.invalidateIntrinsicContentSize()
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        let characterWidth = ("W" as NSString).size(withAttributes: [.font: font]).width
        let columns = max(1, floor((width - iOSLayout.generatorWrapAllowance) / characterWidth))
        let lines = ceil(CGFloat(reservedLength) / columns)
        return CGSize(width: width, height: lines * ceil(font.lineHeight))
    }
}
