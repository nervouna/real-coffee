import AppKit
import SwiftUI
import Testing
@testable import RealCoffee

@Suite
struct ItemListColumnEmptyLayoutTests {
    private static let headerHeight: CGFloat = 44
    private static let footerHeight: CGFloat = 30
    private static let proposedSize = CGSize(width: 320, height: 640)

    @MainActor
    private static func hostedHeight(_ content: some View) -> CGFloat {
        let column = VStack(spacing: 0) {
            Color.clear.frame(height: headerHeight)
            content
            Color.clear.frame(height: footerHeight)
        }
        let controller = NSHostingController(rootView: column)
        return controller.sizeThatFits(in: proposedSize).height
    }

    @Test
    @MainActor
    func watchtowerPlaceholderFillsTheColumn() {
        let height = Self.hostedHeight(
            ContentColumnPlaceholder(
                title: "Watchtower Audit",
                systemImage: "shield.checkerboard",
                description: Text("Inspect findings in the detail pane and click any login to jump to it.")
            )
        )
        #expect(height == Self.proposedSize.height)
    }

    @Test
    @MainActor
    func noItemsPlaceholderFillsTheColumn() {
        let height = Self.hostedHeight(
            ContentColumnPlaceholder(
                title: "No Items",
                systemImage: "tray",
                description: Text("Create an item or sync your vault.")
            )
        )
        #expect(height == Self.proposedSize.height)
    }

    @Test
    @MainActor
    func noMatchesPlaceholderFillsTheColumn() {
        let height = Self.hostedHeight(
            ContentColumnPlaceholder(
                title: "No Matches",
                systemImage: "magnifyingglass",
                description: Text("Try a different search query.")
            )
        )
        #expect(height == Self.proposedSize.height)
    }
}
