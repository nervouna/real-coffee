import CoreText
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
        let model = GeneratorViewModel(defaults: defaults)
        model.prepareCounts()
        _viewModel = State(initialValue: model)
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

                GeneratorOutputCard(
                    store: store, viewModel: viewModel, clipboardBanner: clipboardBanner, onInsert: insertion
                )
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

    private var insertion: ((String) -> Void)? {
        guard let onInsert else { return nil }
        return { value in
            onInsert(value)
            dismiss()
        }
    }

    private var passwordControls: some View {
        Section {
            numberRow(
                "Length",
                value: Binding(get: { viewModel.length }, set: { viewModel.setPasswordLength($0) }),
                range: GeneratorViewModel.lengthRange
            )
            classRow("Uppercase", group: .uppercase)
            classRow("Lowercase", group: .lowercase)
            classRow("Digits", group: .digits)
            classRow("Symbols", group: .symbols)
            Toggle("Exclude ambiguous", isOn: $viewModel.excludeAmbiguous)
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
        return HStack {
            VStack(alignment: .leading, spacing: .zero) {
                Text(title)
                    .foregroundStyle(count == 0 ? .secondary : .primary)
                Text(state)
                    .font(iOSLayout.statusCaption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .accessibilityHidden(true)
            Spacer()
            GeneratorCountStepper(
                title: title, state: state, selection: selection, range: viewModel.countRange(for: group)
            )
            .fixedSize()
        }
        .frame(minHeight: iOSLayout.minimumControlHeight)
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

private struct GeneratorCountStepper: UIViewRepresentable {
    let title: String
    let state: String
    let selection: Binding<Int>
    let range: ClosedRange<Int>

    @MainActor
    final class Coordinator: NSObject {
        var selection: Binding<Int>

        init(selection: Binding<Int>) {
            self.selection = selection
        }

        @objc func changed(_ sender: UIStepper) {
            selection.wrappedValue = Int(sender.value)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(selection: selection)
    }

    func makeUIView(context: Context) -> UIStepper {
        let stepper = UIStepper()
        stepper.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .valueChanged)
        return stepper
    }

    func updateUIView(_ stepper: UIStepper, context: Context) {
        context.coordinator.selection = selection
        if stepper.minimumValue > Double(range.lowerBound) {
            stepper.minimumValue = Double(range.lowerBound)
        }
        stepper.maximumValue = Double(max(range.lowerBound + 1, range.upperBound))
        stepper.minimumValue = Double(range.lowerBound)
        stepper.value = Double(selection.wrappedValue)
        stepper.isEnabled = context.environment.isEnabled && range.lowerBound < range.upperBound
        stepper.accessibilityIdentifier = "generator\(title)Stepper"
        stepper.accessibilityLabel = title
        stepper.accessibilityValue = state
    }
}

struct GeneratorOutputCard: View {
    let store: VaultStore
    let viewModel: GeneratorViewModel
    let clipboardBanner: ClipboardBannerController?
    let onInsert: ((String) -> Void)?
    @ScaledMetric(relativeTo: .title3) private var outputFontSize = iOSLayout.generatorOutputFontSize

    var body: some View {
        VStack(alignment: .leading, spacing: iOSLayout.generatorContentGap) {
            GeneratorOutputText(
                value: viewModel.generatedValue,
                mode: viewModel.mode,
                font: .monospacedSystemFont(ofSize: outputFontSize, weight: .regular)
            )
            .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: iOSLayout.controlGap) {
                if let assessment = viewModel.assessment {
                    StrengthBadge(strength: assessment.strength)
                }
                Spacer()
                Button(action: viewModel.regenerate) {
                    Image(systemName: "arrow.clockwise")
                        .frame(width: iOSLayout.minimumControlHeight, height: iOSLayout.minimumControlHeight)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Regenerate")

                Button(action: copy) {
                    Label("Copy \(viewModel.mode.title)", systemImage: "doc.on.doc")
                        .labelStyle(.iconOnly)
                        .frame(width: iOSLayout.minimumControlHeight, height: iOSLayout.minimumControlHeight)
                        .contentShape(Rectangle())
                }
                .disabled(viewModel.generatedValue.isEmpty)
            }

            if onInsert != nil {
                Button(action: insert) {
                    Text("Use Password")
                        .fontWeight(.semibold)
                        .frame(maxWidth: .infinity, minHeight: iOSLayout.minimumControlHeight)
                        .contentShape(Rectangle())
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

    func insert() {
        onInsert?(viewModel.generatedValue)
    }

    func copy() {
        if let clipboardBanner {
            clipboardBanner.copySensitive(viewModel.generatedValue, label: viewModel.mode.title, store: store)
        } else {
            viewModel.copy(using: store)
        }
    }
}

private final class PasswordGlyphs: NSObject, NSLayoutManagerDelegate {
    var omitted = 0..<0

    func layoutManager(
        _ manager: NSLayoutManager, shouldGenerateGlyphs glyphs: UnsafePointer<CGGlyph>,
        properties: UnsafePointer<NSLayoutManager.GlyphProperty>, characterIndexes: UnsafePointer<Int>,
        font: UIFont, forGlyphRange range: NSRange
    ) -> Int {
        guard !omitted.isEmpty else { return 0 }
        var character: UniChar = 0x2026
        var ellipsis = CGGlyph()
        guard CTFontGetGlyphsForCharacters(font as CTFont, &character, &ellipsis, 1) else { return 0 }
        var display = Array(UnsafeBufferPointer(start: glyphs, count: range.length))
        var flags = Array(UnsafeBufferPointer(start: properties, count: range.length))
        for i in display.indices where omitted.contains(characterIndexes[i]) {
            if characterIndexes[i] == omitted.lowerBound {
                display[i] = ellipsis
            } else {
                flags[i].insert(.null)
            }
        }
        manager.setGlyphs(display, properties: flags, characterIndexes: characterIndexes, font: font, forGlyphRange: range)
        return range.length
    }
}

private final class GeneratorOutputHost: UIView {
    let textView = UITextView(usingTextLayoutManager: false)
    let passwordGlyphs = PasswordGlyphs()

    override func layoutSubviews() {
        super.layoutSubviews()
        textView.frame = bounds
        let omitted = omittedCharacters()
        if omitted != passwordGlyphs.omitted {
            passwordGlyphs.omitted = omitted
            textView.layoutManager.invalidateGlyphs(
                forCharacterRange: NSRange(location: 0, length: textView.textStorage.length),
                changeInLength: 0, actualCharacterRange: nil
            )
        }
    }

    private func omittedCharacters() -> Range<Int> {
        let width = textView.bounds.width
        guard textView.textContainer.maximumNumberOfLines == 1, width > 0, let font = textView.font else { return 0..<0 }
        let attributes: [NSAttributedString.Key: Any] = [.font: font]
        let text = textView.textStorage.string as NSString
        let count = text.length
        guard text.size(withAttributes: attributes).width > width else { return 0..<0 }
        let advance = ("W" as NSString).size(withAttributes: attributes).width
        let ellipsis = ("…" as NSString).size(withAttributes: attributes).width
        let visible = min(count - 1, max(0, Int((width - ellipsis) / advance)))
        let suffix = visible / 2
        return (visible - suffix)..<(count - suffix)
    }
}

private struct GeneratorOutputText: UIViewRepresentable {
    let value: String
    let mode: GeneratorViewModel.Mode
    let font: UIFont

    func makeUIView(context: Context) -> GeneratorOutputHost {
        let host = GeneratorOutputHost()
        let view = host.textView
        host.addSubview(view)
        view.layoutManager.delegate = host.passwordGlyphs
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = .zero
        view.accessibilityIdentifier = "generatorOutput"
        return host
    }

    func updateUIView(_ host: GeneratorOutputHost, context: Context) {
        let view = host.textView
        let lineBreak: NSLineBreakMode = mode == .password ? .byTruncatingMiddle : .byCharWrapping
        if view.text != value || view.textContainer.lineBreakMode != lineBreak {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = lineBreak
            view.attributedText = NSAttributedString(
                string: value,
                attributes: [.font: font, .foregroundColor: UIColor.label, .paragraphStyle: paragraph, .ligature: 0]
            )
            view.accessibilityValue = value
        }
        if view.font != font {
            view.font = font
            view.invalidateIntrinsicContentSize()
        }
        let limit = mode == .password ? 1 : 0
        if view.textContainer.maximumNumberOfLines != limit {
            view.textContainer.maximumNumberOfLines = limit
            view.invalidateIntrinsicContentSize()
        }
        if view.textContainer.lineBreakMode != lineBreak {
            view.textContainer.lineBreakMode = lineBreak
        }
        host.setNeedsLayout()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: GeneratorOutputHost, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        let lineHeight = ceil(font.lineHeight)
        if mode == .password {
            return CGSize(width: width, height: lineHeight)
        }
        let words = GeneratorViewModel.wordCountRange.upperBound
        let longestWordLength = 9
        let separators = words - 1
        let extraDigit = 1
        let reservedLength = words * longestWordLength + separators + extraDigit
        let characterWidth = ("W" as NSString).size(withAttributes: [.font: font]).width
        let columns = max(1, floor((width - iOSLayout.generatorWrapAllowance) / characterWidth))
        let lines = ceil(CGFloat(reservedLength) / columns)
        return CGSize(width: width, height: lines * lineHeight)
    }
}
