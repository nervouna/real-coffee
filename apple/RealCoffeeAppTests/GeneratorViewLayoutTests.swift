import AppKit
import SwiftUI
import Testing
@testable import RealCoffee

@Suite
struct GeneratorViewLayoutTests {
    private static let proposedSize = CGSize(width: 440, height: 2000)

    private struct State: Sendable {
        let name: String
        let options: [String: any Sendable]
    }

    private static let states: [State] = [
        State(name: "password length 8", options: ["generator.mode": "password", "generator.length": 8]),
        State(name: "password length 128", options: ["generator.mode": "password", "generator.length": 128]),
        State(
            name: "password length 128, symbols off",
            options: ["generator.mode": "password", "generator.length": 128, "generator.includeSymbols": false]
        ),
        State(
            name: "password length 20, only lowercase",
            options: [
                "generator.mode": "password",
                "generator.includeUppercase": false,
                "generator.includeDigits": false,
                "generator.includeSymbols": false,
            ]
        ),
        State(name: "passphrase 3 words", options: ["generator.mode": "passphrase", "generator.wordCount": 3]),
        State(name: "passphrase 20 words", options: ["generator.mode": "passphrase", "generator.wordCount": 20]),
    ]

    @MainActor
    private static func fittingSize(of state: State) -> CGSize {
        let suiteName = "io.damao.realcoffee.apptest.generator-layout.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        for (key, value) in state.options {
            defaults.set(value, forKey: key)
        }
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        let controller = NSHostingController(
            rootView: GeneratorView(store: harness.store, defaults: defaults)
        )
        return controller.sizeThatFits(in: proposedSize)
    }

    @Test
    @MainActor
    func sheetKeepsOneSizeAcrossValueLengthClassesAndMode() {
        let sizes = Self.states.map { ($0, Self.fittingSize(of: $0)) }
        for (state, size) in sizes {
            print("generator fitting size [\(state.name)]: \(size.width) x \(size.height)")
        }
        let reference = sizes[0].1
        #expect(reference.width == 440)
        #expect(reference.height > 0)
        for (state, size) in sizes {
            #expect(size == reference, "\(state.name) fits \(size) instead of \(reference)")
        }
    }
}
