import RealCoffeeKit
import SwiftUI
import XCTest
@testable import RealCoffeeiOS

final class iOSFilterBarLayoutTests: XCTestCase {
    func testBothRestingEdgesUseOnlyTheMarginInsideTheColumn() throws {
        for direction in [LayoutDirection.leftToRight, .rightToLeft] {
            try checkEdges(columnWidth: 402, gutter: 0, cardInset: 16, direction: direction)
            try checkEdges(columnWidth: 440, gutter: 0, cardInset: 20, direction: direction)
            try checkEdges(columnWidth: 384, gutter: 10, cardInset: 16, direction: direction)
            try checkEdges(columnWidth: 480, gutter: 10, cardInset: 20, direction: direction)
        }
    }

    private func checkEdges(
        columnWidth: CGFloat, gutter: CGFloat, cardInset: CGFloat, direction: LayoutDirection
    ) throws {
        var layout = iOSFilterBarLayout()
        let column = CGRect(x: gutter, y: 75, width: columnWidth, height: 48)
        let card = column.insetBy(dx: cardInset, dy: 0)
        let space = iOSFilterBarLayout.Column(
            width: columnWidth, leading: gutter, trailing: 0, direction: direction,
            sizeClass: gutter > 0 ? .regular : .compact
        )
        layout.updateColumn(space)
        layout.measure(.init(column: space, expanded: true, bounds: column))
        XCTAssertNil(layout.viewport)
        layout.measure(.init(column: space, expanded: false, bounds: card))
        XCTAssertTrue(layout.expanded)
        XCTAssertNil(layout.margins)
        layout.measure(.init(column: space, expanded: false, bounds: column))
        let safe = EdgeInsets(top: 0, leading: gutter, bottom: 0, trailing: 0)
        let viewport = iOSFilterBarLayout.horizontalBounds(column, safeArea: safe, direction: direction)
        layout.measure(.init(column: space, expanded: true, bounds: viewport))
        let margins = try XCTUnwrap(layout.margins)
        XCTAssertEqual(margins.leading, cardInset - gutter)
        XCTAssertEqual(margins.trailing, cardInset)
        let left = direction == .rightToLeft ? margins.trailing : margins.leading
        let right = direction == .rightToLeft ? margins.leading : margins.trailing
        XCTAssertEqual(viewport.minX + left + iOSLayout.contentInset, card.minX + 16, accuracy: 1)
        XCTAssertEqual(viewport.maxX - right - iOSLayout.contentInset, card.maxX - 16, accuracy: 1)
        layout.measure(.init(column: space, expanded: true, bounds: column))
        let updated = try XCTUnwrap(layout.margins)
        XCTAssertEqual(updated.leading, cardInset)
        XCTAssertEqual(updated.trailing, cardInset)
    }

    func testReplacingTheColumnDiscardsStaleMeasurementsEvenAtTheSameWidth() throws {
        typealias Column = iOSFilterBarLayout.Column
        let phone = Column(width: 402, leading: 0, trailing: 0, direction: .leftToRight, sizeClass: .compact)
        let tablet = Column(width: 384, leading: 10, trailing: 0, direction: .leftToRight, sizeClass: .regular)
        let phoneCard = CGRect(x: 16, y: 0, width: 370, height: 0)
        let phoneViewport = CGRect(x: 0, y: 0, width: 402, height: 0)
        let tabletCard = CGRect(x: 26, y: 0, width: 342, height: 0)
        let tabletViewport = CGRect(x: 10, y: 0, width: 374, height: 0)
        var layout = iOSFilterBarLayout()
        layout.updateColumn(phone)
        layout.measure(.init(column: phone, expanded: false, bounds: phoneCard))
        layout.measure(.init(column: phone, expanded: true, bounds: phoneViewport))
        XCTAssertNotNil(layout.margins)
        layout.invalidateIfNeeded(sizeClass: .regular, direction: .leftToRight)
        XCTAssertNil(layout.margins)
        layout.updateColumn(tablet)
        layout.measure(.init(column: phone, expanded: false, bounds: phoneCard))
        XCTAssertFalse(layout.expanded)
        layout.measure(.init(column: tablet, expanded: false, bounds: tabletCard))
        layout.measure(.init(column: phone, expanded: true, bounds: phoneViewport))
        XCTAssertNil(layout.viewport)
        layout.measure(.init(column: tablet, expanded: true, bounds: tabletViewport))
        layout.updateColumn(tablet)
        let margins = try XCTUnwrap(layout.margins)
        XCTAssertEqual(tabletViewport.minX + margins.leading + iOSLayout.contentInset, 42, accuracy: 1)
        XCTAssertEqual(tabletViewport.maxX - margins.trailing - iOSLayout.contentInset, 352, accuracy: 1)
        for changed in [
            Column(width: 402, leading: 10, trailing: 0, direction: .leftToRight, sizeClass: .regular),
            Column(width: 384, leading: 10, trailing: 0, direction: .leftToRight, sizeClass: .compact),
            Column(width: 384, leading: 0, trailing: 0, direction: .leftToRight, sizeClass: .regular),
            Column(width: 384, leading: 10, trailing: 8, direction: .leftToRight, sizeClass: .regular),
            Column(width: 384, leading: 10, trailing: 0, direction: .rightToLeft, sizeClass: .regular),
        ] {
            var resized = layout
            resized.updateColumn(changed)
            XCTAssertFalse(resized.expanded)
            XCTAssertNil(resized.viewport)
            XCTAssertNil(resized.margins)
        }
        layout.invalidateIfNeeded(sizeClass: .regular, direction: .rightToLeft)
        XCTAssertFalse(layout.expanded)
    }

    func testContentInsetsAndSectionGuttersDoNotAddTheSameMarginTwice() throws {
        typealias Column = iOSFilterBarLayout.Column
        let phone = Column(width: 402, leading: 10, trailing: 10, direction: .leftToRight, sizeClass: .compact)
        let tablet = Column(width: 402, leading: 0, trailing: 0, direction: .leftToRight, sizeClass: .regular)
        let card = CGRect(x: 26, y: 0, width: 350, height: 0)
        let full = CGRect(x: 0, y: 0, width: 402, height: 0)
        let inset = CGRect(x: 10, y: 0, width: 382, height: 0)
        let automatic = EdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 10)
        var layout = iOSFilterBarLayout()
        layout.updateColumn(phone)
        layout.measure(.init(column: phone, expanded: false, bounds: card))
        layout.measure(.init(column: phone, expanded: true, bounds: full))
        layout.setContentInsets(automatic, in: phone)
        XCTAssertEqual(layout.viewport, inset)
        let expected = EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16)
        XCTAssertEqual(layout.margins, expected)
        layout.updateColumn(tablet)
        layout.measure(.init(column: tablet, expanded: false, bounds: card))
        layout.measure(.init(column: tablet, expanded: true, bounds: inset))
        layout.setContentInsets(automatic, in: phone)
        XCTAssertEqual(layout.viewport, inset)
        XCTAssertEqual(layout.margins, expected)
    }

    func testExpandedSectionExtendsOnlyTheScrollerAndKeepsBothRestingEdges() throws {
        let card = CGRect(x: 26, y: 0, width: 354, height: 0)
        let section = CGRect(x: 10, y: 0, width: 386, height: 0)
        let full = CGRect(x: 0, y: 0, width: 402, height: 0)
        for direction in [LayoutDirection.leftToRight, .rightToLeft] {
            let leading: CGFloat = direction == .rightToLeft ? 6 : 10
            let trailing: CGFloat = direction == .rightToLeft ? 10 : 6
            let column = iOSFilterBarLayout.Column(
                width: full.width, leading: leading, trailing: trailing, direction: direction, sizeClass: .compact
            )
            var layout = iOSFilterBarLayout()
            layout.updateColumn(column)
            let sample = iOSFilterBarLayout.Measurement(column: column, expanded: true, bounds: section)
            layout.measureSection(sample)
            XCTAssertEqual(layout.sectionPadding, EdgeInsets())
            layout.measure(.init(column: column, expanded: false, bounds: card))
            layout.measureSection(sample)
            let padding = layout.sectionPadding
            XCTAssertEqual(padding.leading, -leading)
            XCTAssertEqual(padding.trailing, -trailing)
            let left = direction == .rightToLeft ? padding.trailing : padding.leading
            let right = direction == .rightToLeft ? padding.leading : padding.trailing
            XCTAssertEqual(section.minX + left, full.minX, accuracy: 1)
            XCTAssertEqual(section.maxX - right, full.maxX, accuracy: 1)
            layout.measure(.init(column: column, expanded: true, bounds: full))
            XCTAssertEqual(layout.sectionPadding, padding)
            let raw = try XCTUnwrap(layout.margins)
            XCTAssertEqual(raw.leading, 16 + leading)
            XCTAssertEqual(raw.trailing, 16 + trailing)
            layout.setContentInsets(EdgeInsets(top: 0, leading: leading, bottom: 0, trailing: trailing), in: column)
            XCTAssertEqual(layout.viewport, section)
            let margins = try XCTUnwrap(layout.margins)
            XCTAssertEqual(margins.leading, 16)
            XCTAssertEqual(margins.trailing, 16)
            XCTAssertEqual(section.minX + margins.leading + iOSLayout.contentInset, card.minX + 16, accuracy: 1)
            XCTAssertEqual(section.maxX - margins.trailing - iOSLayout.contentInset, card.maxX - 16, accuracy: 1)
            layout.measureSection(.init(column: column, expanded: true, bounds: full))
            XCTAssertEqual(layout.sectionPadding, EdgeInsets())
            layout.measureSection(sample)
            layout.updateColumn(.init(width: 384, leading: 0, trailing: 0, direction: direction, sizeClass: .regular))
            layout.measureSection(sample)
            XCTAssertEqual(layout.sectionPadding, EdgeInsets())
        }
    }

    func testNativeScrollerUsesThePhysicalColumnOnceWhenSwiftUIHasAlreadyInsetTheSpace() {
        for direction in [LayoutDirection.leftToRight, .rightToLeft] {
            let column = iOSFilterBarLayout.Column(
                width: 386, leading: 0, trailing: 0, direction: direction, sizeClass: .compact
            )
            let native = iOSFilterBarLayout.NativeColumn(width: 402, left: 10, right: 6)
            let card = CGRect(x: 16, y: 0, width: 354, height: 0)
            func section(left: CGFloat, right: CGFloat) -> iOSFilterBarLayout.Measurement {
                let bounds = CGRect(x: left, y: 0, width: native.width - left - right, height: 0)
                return .init(column: column, expanded: true, bounds: bounds)
            }
            var layout = iOSFilterBarLayout()
            layout.updateColumn(column)
            layout.measureSection(section(left: 10, right: 6), native: native)
            XCTAssertNil(layout.nativeColumn)
            layout.measure(.init(column: column, expanded: false, bounds: card))
            layout.measureSection(section(left: 10, right: 6), native: native)
            let expected = EdgeInsets(
                top: 0, leading: direction == .leftToRight ? -10 : -6,
                bottom: 0, trailing: direction == .leftToRight ? -6 : -10
            )
            XCTAssertEqual(layout.sectionPadding, expected)
            let corrected = layout
            layout.measureSection(section(left: 0, right: 0), native: native)
            XCTAssertEqual(layout, corrected)
            layout.measureSection(section(left: 10, right: 6), native: native)
            XCTAssertEqual(layout, corrected)
            let rotated = iOSFilterBarLayout.NativeColumn(width: 402, left: 0, right: 8)
            layout.measureSection(section(left: -10, right: 2), native: rotated)
            XCTAssertEqual(layout.sectionPadding, EdgeInsets())
            layout.measureSection(section(left: 0, right: 8), native: rotated)
            XCTAssertEqual(layout.sectionPadding.leading, direction == .leftToRight ? 0 : -8)
            XCTAssertEqual(layout.sectionPadding.trailing, direction == .leftToRight ? -8 : 0)
            layout.updateColumn(.init(width: 384, leading: 0, trailing: 0, direction: direction, sizeClass: .regular))
            layout.measureSection(section(left: 10, right: 6), native: native)
            XCTAssertNil(layout.nativeColumn)
            XCTAssertEqual(layout.sectionPadding, EdgeInsets())
        }
    }

    func testCurrentCardReplacesTheOldSectionWidthOnBothEdges() throws {
        for direction in [LayoutDirection.leftToRight, .rightToLeft] {
            let column = iOSFilterBarLayout.Column(
                width: 382, leading: 0, trailing: 0, direction: direction, sizeClass: .compact
            )
            let viewport = CGRect(x: 0, y: 0, width: 382, height: 0)
            let oldCard = CGRect(x: 16, y: 0, width: 370, height: 0)
            let current = CGRect(x: 16, y: 0, width: 350, height: 64)
            let sample = iOSFilterBarLayout.Measurement(column: column, expanded: true, bounds: viewport)
            var layout = iOSFilterBarLayout()
            layout.updateColumn(column)
            layout.measure(.init(column: column, expanded: false, bounds: oldCard))
            layout.measure(sample)
            XCTAssertNotNil(layout.margins)
            let native = iOSFilterBarLayout.NativeColumn(width: 382, left: 0, right: 0)
            layout.measureSection(sample, native: native, cardFrame: oldCard)
            XCTAssertNil(layout.nativeCardMargins)
            layout.measureSection(sample, native: native, cardFrame: current)
            let margins = try XCTUnwrap(layout.margins)
            XCTAssertEqual(margins.leading, 16)
            XCTAssertEqual(margins.trailing, 16)
            layout.measureSection(sample, native: native, cardFrame: oldCard)
            XCTAssertEqual(layout.nativeCardMargins, margins)
            let asymmetric = iOSFilterBarLayout.NativeColumn(width: 398, left: 10, right: 6)
            layout.measureSection(sample, native: asymmetric)
            XCTAssertNil(layout.nativeCardMargins)
            let insetCard = CGRect(x: 26, y: 0, width: 346, height: 64)
            layout.measureSection(sample, native: asymmetric, cardFrame: insetCard)
            let corrected = try XCTUnwrap(layout.margins)
            XCTAssertEqual(corrected.leading, direction == .leftToRight ? 16 : 20)
            XCTAssertEqual(corrected.trailing, direction == .leftToRight ? 20 : 16)
            let replacement = iOSFilterBarLayout.Column(
                width: 402, leading: 0, trailing: 0, direction: direction, sizeClass: .compact
            )
            layout.updateColumn(replacement)
            layout.measureSection(sample, native: native, cardFrame: current)
            XCTAssertNil(layout.nativeCardMargins)
        }
    }

    func testNativeEdgesCanArriveSeparatelyAndContentOnlyAddsTheMissingSafeArea() {
        for direction in [LayoutDirection.leftToRight, .rightToLeft] {
            let column = iOSFilterBarLayout.Column(
                width: 386, leading: 0, trailing: 0, direction: direction, sizeClass: .compact
            )
            let native = iOSFilterBarLayout.NativeColumn(width: 402, left: 10, right: 6)
            func section(_ x: CGFloat, _ width: CGFloat) -> iOSFilterBarLayout.Measurement {
                let bounds = CGRect(x: x, y: 0, width: width, height: 0)
                return .init(column: column, expanded: true, bounds: bounds)
            }
            func edges(_ left: CGFloat, _ right: CGFloat) -> EdgeInsets {
                let leading = direction == .leftToRight ? left : right
                let trailing = direction == .leftToRight ? right : left
                return EdgeInsets(top: 0, leading: leading, bottom: 0, trailing: trailing)
            }
            var layout = iOSFilterBarLayout()
            layout.updateColumn(column)
            let card = CGRect(x: 16, y: 0, width: 354, height: 0)
            layout.measure(.init(column: column, expanded: false, bounds: card))
            let full = section(0, 402)
            layout.measureSection(section(10, 392), native: native)
            XCTAssertEqual(layout.sectionPadding, edges(-10, 0))
            layout.measureSection(full, native: native)
            XCTAssertEqual(layout.sectionPadding, edges(-10, 0))
            layout.measureSection(section(0, 396), native: native)
            XCTAssertEqual(layout.sectionPadding, edges(-10, -6))
            layout.measureSection(full, native: native)
            XCTAssertEqual(layout.sectionPadding, edges(-10, -6))
            layout.measureContent(adjustedLeft: 4, adjustedRight: 6, applied: EdgeInsets(), in: column)
            XCTAssertEqual(layout.scrollMargins, edges(6, 0))
            layout.measureContent(adjustedLeft: 10, adjustedRight: 6, applied: edges(6, 0), in: column)
            XCTAssertEqual(layout.scrollMargins, edges(6, 0))
            layout.measureContent(adjustedLeft: 0, adjustedRight: 0, applied: EdgeInsets(), in: column)
            XCTAssertEqual(layout.scrollMargins, edges(6, 0))
            layout.measureContent(adjustedLeft: 16, adjustedRight: 6, applied: edges(6, 0), in: column)
            XCTAssertEqual(layout.scrollMargins, EdgeInsets())
            layout.measureContent(adjustedLeft: 0, adjustedRight: 0, applied: EdgeInsets(), in: column)
            XCTAssertEqual(layout.scrollMargins, edges(10, 6))
            layout.measureContent(adjustedLeft: 10, adjustedRight: 6, applied: edges(10, 6), in: column)
            XCTAssertEqual(layout.scrollMargins, edges(10, 6))
            layout.updateColumn(.init(width: 384, leading: 0, trailing: 0, direction: direction, sizeClass: .regular))
            layout.measureContent(adjustedLeft: 0, adjustedRight: 0, applied: EdgeInsets(), in: column)
            XCTAssertEqual(layout.scrollMargins, EdgeInsets())
        }
    }

    @MainActor
    private func withMountedList(
        _ check: @MainActor (UIWindow, UIViewController, VaultSplitViewModel, VaultStore, FilterTestTab) async throws -> Void
    ) async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        let store = harness.store
        let longName = "Northwind design and engineering shared services in Singapore"
        harness.engine.storedItems = [
            iOSTestFixtures.login(id: "long", name: longName, favorite: true),
            iOSTestFixtures.login(id: "service", name: "Service", isApiCredential: true),
            iOSTestFixtures.card(id: "card", name: "Card"),
            iOSTestFixtures.identity(id: "identity", name: "Identity"),
            iOSTestFixtures.sshKey(id: "key", name: "Key"),
            iOSTestFixtures.secureNote(id: "note", name: "Note", notes: "Checklist"),
            iOSTestFixtures.secureNote(id: "config", name: "Config", notes: "REGION=west"),
            iOSTestFixtures.login(id: "removed", name: longName, deletedDate: "2026-12-20T00:00:00Z"),
        ]
        for index in 1...4 {
            harness.engine.storedItems.append(iOSTestFixtures.login(id: "row-\(index)", name: "Office \(index)"))
        }
        _ = try await store.signIn(
            baseUrl: "https://vault.invalid", email: "layout@example.invalid", masterPassword: UUID().uuidString
        )
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let model = VaultSplitViewModel(userDefaults: harness.userDefaults)
        @Bindable var tab = FilterTestTab()
        let vault = iOSVaultListView(
            store: store, splitViewModel: model, clipboardBanner: ClipboardBannerController(),
            lifecycleCoordinator: iOSAppLifecycleCoordinator(store: store, userDefaults: harness.userDefaults),
            selectedTab: $tab.selection
        )
        let root = UIViewController()
        let host = UIHostingController(rootView: vault)
        window.tintColor = .systemBlue
        window.overrideUserInterfaceStyle = .dark
        window.rootViewController = root
        host.traitOverrides.horizontalSizeClass = .compact
        root.addChild(host)
        host.view.frame = window.bounds
        root.view.addSubview(host.view)
        host.didMove(toParent: root)
        window.isHidden = false

        try await check(window, host, model, store, tab)
    }

    @MainActor
    func testMountedListKeepsBothEndsAlignedAfterResizeAndSearchInBothAppearances() async throws {
        try await withMountedList { window, host, model, store, _ in
            let counts: [(VaultSidebarSection, Int)] = [
                (.allItems, 11), (.favorites, 1), (.logins, 5), (.apiCredentials, 1), (.secureNotes, 2),
                (.environments, 1), (.cards, 1), (.identities, 1), (.sshKeys, 1), (.trash, 1),
            ]
            XCTAssertEqual(iOSVaultCategories.chips.map(\.section), counts.map { $0.0 })
            for style in [UIUserInterfaceStyle.light, .dark] {
                window.overrideUserInterfaceStyle = style
                host.view.frame = window.bounds
                model.searchQuery = ""
                var previous: Placement?
                for (section, rows) in counts {
                    model.selectVaultSection(section, store: store)
                    XCTAssertEqual(model.selectedSection, section)
                    XCTAssertEqual(model.count(for: section, in: store), rows)
                    previous = try await checkSelection(
                        in: window, host: host, section: section, rows: rows, after: previous
                    )
                }

                host.view.frame = window.bounds.insetBy(dx: 10, dy: 0)
                model.searchQuery = "Northwind"
                try await checkSelection(in: window, host: host, section: .trash, rows: 1)
                model.selectVaultSection(.allItems, store: store)
                try await checkSelection(in: window, host: host, section: .allItems, rows: 1)
                XCTAssertEqual(model.filteredItems(in: store).map(\.id), ["long"])
                XCTAssertEqual(model.count(for: .allItems, in: store), 11)
            }
        }
    }

    @MainActor
    func testTrashEdgeTracksAResizeAndSearchAppliedIndependently() async throws {
        try await withMountedList { window, host, model, store, _ in
            model.selectVaultSection(.trash, store: store)
            let wide = try await checkSelection(in: window, host: host, section: .trash, rows: 1)
            host.view.frame = window.bounds.insetBy(dx: 10, dy: 0)
            let narrow = try await checkSelection(in: window, host: host, section: .trash, rows: 1)
            XCTAssertLessThan(narrow.card.width, wide.card.width)
            model.searchQuery = "Northwind"
            let searched = try await checkSelection(in: window, host: host, section: .trash, rows: 1)
            XCTAssertEqual(searched.card.maxX, narrow.card.maxX, accuracy: 1)
            host.view.frame = window.bounds
            let restored = try await checkSelection(in: window, host: host, section: .trash, rows: 1)
            XCTAssertEqual(restored.card.maxX, wide.card.maxX, accuracy: 1)
            XCTAssertEqual(model.selectedSection, .trash)
        }
    }

    @MainActor
    func testHorizontalSafeAreaChangesWithoutResizingTheWindow() async throws {
        try await withMountedList { window, host, model, store, _ in
            let original = try await checkSelection(in: window, host: host, section: .allItems, rows: 11)
            host.additionalSafeAreaInsets = UIEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
            let inset = try await checkSelection(in: window, host: host, section: .allItems, rows: 11)
            XCTAssertGreaterThan(inset.card.minX, original.card.minX)
            XCTAssertLessThan(inset.card.maxX, original.card.maxX)
            XCTAssertGreaterThanOrEqual(host.view.safeAreaInsets.left, 10)
            XCTAssertGreaterThanOrEqual(host.view.safeAreaInsets.right, 10)
            model.selectVaultSection(.trash, store: store)
            try await checkSelection(in: window, host: host, section: .trash, rows: 1)
        }
    }

    @MainActor
    func testInactiveVaultRemeasuresTheRegularPrimaryAndCompactColumnOnReturn() async throws {
        try await withMountedList { window, host, model, store, tab in
            model.selectVaultSection(.trash, store: store)
            try await checkSelection(in: window, host: host, section: .trash, rows: 1)
            tab.selection = .settings
            host.view.frame = CGRect(x: 0, y: 0, width: 1032, height: window.bounds.height)
            host.traitOverrides.horizontalSizeClass = .regular
            try await checkSelection(in: window, host: host, section: .trash, rows: 1)
            tab.selection = .vault
            model.selectVaultSection(.allItems, store: store)
            try await checkSelection(in: window, host: host, section: .allItems, rows: 11)
            host.traitOverrides.horizontalSizeClass = .compact
            host.view.frame = window.bounds
            try await checkSelection(in: window, host: host, section: .allItems, rows: 11)
        }
    }

    @MainActor
    private func horizontalViewport(of view: UIView, in window: UIWindow, content: UIEdgeInsets? = nil) -> CGRect {
        let insets = content ?? view.safeAreaInsets
        var bounds = view.bounds
        bounds.origin.x += insets.left
        bounds.size.width -= insets.left + insets.right
        return view.convert(bounds, to: window)
    }

    @MainActor
    private func columnFrame(
        of list: UICollectionView, host: UIViewController, window: UIWindow, check: inout GeometryCheck
    ) -> CGRect? {
        let listFrame = list.convert(list.bounds, to: window)
        if host.traitOverrides.horizontalSizeClass == .compact {
            let raw = host.view.convert(host.view.bounds, to: window)
            guard check.matches(abs(listFrame.minX - raw.minX) <= 1),
                  check.matches(abs(listFrame.maxX - raw.maxX) <= 1) else { return nil }
            return horizontalViewport(of: host.view, in: window)
        }
        var responder: UIResponder? = list
        while let current = responder, !(current is UISplitViewController) {
            responder = current.next
        }
        guard let split = check.found(responder as? UISplitViewController),
              check.matches(!split.isCollapsed) else { return nil }
        let controller = split.style == .unspecified ? split.viewControllers.first : split.viewController(for: .primary)
        guard let primary = check.found(controller?.viewIfLoaded),
              check.matches(list.isDescendant(of: primary)) else { return nil }
        let raw = primary.convert(primary.bounds, to: window).intersection(split.view.convert(split.view.bounds, to: window))
        guard check.matches(abs(listFrame.minX - raw.minX) <= 1),
              check.matches(abs(listFrame.maxX - raw.maxX) <= 1) else { return nil }
        let frame = horizontalViewport(of: primary, in: window)
        let column = frame.intersection(horizontalViewport(of: split.view, in: window))
        guard check.matches((320...490).contains(column.width)) else { return nil }
        return column
    }

    private struct Placement {
        let card: CGRect
        let contentEnd: CGFloat
    }

    private struct GeometryCheck {
        private(set) var failedAt: UInt?

        mutating func matches(_ condition: Bool, line: UInt = #line) -> Bool {
            if !condition { failedAt = line }
            return condition
        }

        mutating func found<T>(_ value: T?, line: UInt = #line) -> T? {
            if value == nil { failedAt = line }
            return value
        }
    }

    @MainActor
    @discardableResult
    private func checkSelection(
        in window: UIWindow, host: UIViewController, section: VaultSidebarSection, rows: Int,
        after preceding: Placement? = nil, line: UInt = #line
    ) async throws -> Placement {
        var previous: ClosedRange<CGFloat>?
        var check = GeometryCheck()
        var pixels = GeometryCheck()
        let deadline = ContinuousClock.now + .seconds(4)
        repeat {
            try await Task.sleep(for: .milliseconds(75))
            window.layoutIfNeeded()
            check = GeometryCheck()
            pixels = GeometryCheck()
            let collection = descendant(UICollectionView.self, in: host.view, matching: { $0.bounds.height > 300 })
            guard let list = check.found(collection),
                  check.matches(list.traitCollection.userInterfaceStyle == window.overrideUserInterfaceStyle),
                  let column = columnFrame(of: list, host: host, window: window, check: &check) else { continue }
            let sections = (0..<list.numberOfSections).filter { list.numberOfItems(inSection: $0) > 0 }
            guard check.matches(sections.count == 2),
                  check.matches(list.numberOfItems(inSection: sections[1]) == rows),
                  let filter = check.found(list.cellForItem(at: IndexPath(item: 0, section: sections[0]))),
                  let item = check.found(list.cellForItem(at: IndexPath(item: 0, section: sections[1])))
            else { continue }
            let scroll = descendant(UIScrollView.self, in: filter, matching: { $0.contentSize.width > $0.bounds.width })
            guard let scroller = check.found(scroll) else { continue }
            let card = item.convert(item.bounds, to: window)
            let countLabel = descendant(UILabel.self, in: list, matching: { $0.accessibilityIdentifier == "vaultItemCount" })
            guard let count = check.found(countLabel), check.matches(count.isAccessibilityElement),
                  check.matches(count.text == "\(rows) \(rows == 1 ? "item" : "items")") else { continue }
            let countFrame = count.convert(count.bounds, to: window)
            guard check.matches(!countFrame.isEmpty), check.matches(countFrame.width < card.width / 2),
                  check.matches(abs(countFrame.minX - card.minX - 16) <= 1) else { continue }
            let bar = scroller.convert(scroller.bounds, to: window)
            let listFrame = list.convert(list.bounds, to: window)
            let full = if #available(iOS 26.0, *) { listFrame } else { card }
            var appliedLeft: CGFloat = 0
            var appliedRight: CGFloat = 0
            var trailingMargin: CGFloat?
            if #available(iOS 26.0, *) {
                let anchor = descendant(iOSFilterSectionProbe.Marker.self, in: scroller, matching: { _ in true })
                guard let marker = check.found(anchor),
                      check.matches(!marker.isUserInteractionEnabled),
                      check.matches(!marker.isAccessibilityElement),
                      let probe = check.found(marker.probe),
                      check.matches(probe.layout.column == probe.column),
                      check.matches(probe.layout.expanded),
                      check.matches(probe.viewport.size.width > 0),
                      check.matches(probe.layout.viewport == probe.viewport),
                      check.matches(marker.layoutUpdate == nil) else { continue }
                guard case .ready(let observedScroll, let observedList) = marker.containers(in: window) else {
                    _ = check.matches(false)
                    continue
                }
                guard check.matches(observedScroll === scroller),
                      check.matches(observedList === list),
                      let native = check.found(probe.layout.nativeColumn),
                      check.matches(abs(native.width - listFrame.width) <= 1),
                      check.matches(abs(native.left - list.safeAreaInsets.left) <= 1),
                      check.matches(abs(native.right - list.safeAreaInsets.right) <= 1) else { continue }
                let left = card.minX - listFrame.minX - native.left
                let right = listFrame.maxX - native.right - card.maxX
                let reversed = probe.column.direction == .rightToLeft
                guard let nativeMargins = check.found(probe.layout.nativeCardMargins),
                      check.matches(abs(nativeMargins.leading - (reversed ? right : left)) <= 1),
                      check.matches(abs(nativeMargins.trailing - (reversed ? left : right)) <= 1) else { continue }
                let margins = probe.appliedMargins
                trailingMargin = probe.layout.margins?.trailing
                appliedLeft = probe.column.direction == .leftToRight ? margins.leading : margins.trailing
                appliedRight = probe.column.direction == .leftToRight ? margins.trailing : margins.leading
                let padding = probe.layout.sectionPadding
                if bar.minX > full.minX + 1 {
                    let left = probe.column.direction == .leftToRight ? padding.leading : padding.trailing
                    guard check.matches(native.left > 0),
                          check.matches(left < 0) else { continue }
                }
                if bar.maxX < full.maxX - 1 {
                    let right = probe.column.direction == .leftToRight ? padding.trailing : padding.leading
                    guard check.matches(native.right > 0),
                          check.matches(right < 0) else { continue }
                }
            }
            guard check.matches(bar.minX >= full.minX - 1),
                  check.matches(bar.minX <= full.minX + 1),
                  check.matches(bar.maxX >= full.maxX - 1),
                  check.matches(bar.maxX <= full.maxX + 1) else { continue }
            guard check.matches(window.bounds.contains(bar)), check.matches(!bar.isEmpty) else { continue }
            let bounds = horizontalViewport(of: list, in: window)
            let expected = if #available(iOS 26.0, *) { bounds } else { card }
            let strip = CGRect(x: bar.minX, y: bar.midY, width: bar.width, height: 1)
            let range = try selectedPixels(in: strip, window: window)
            defer { previous = range }
            let placement = pixelPlacement(
                range, previous: previous, after: preceding, offset: scroller.contentOffset.x - bar.minX,
                section: section, card: card, column: expected, check: &pixels
            )
            let safe = horizontalViewport(of: scroller, in: window)
            let viewport = horizontalViewport(of: scroller, in: window, content: scroller.adjustedContentInset)
            if #available(iOS 26.0, *), section == .trash {
                let insets = scroller.adjustedContentInset
                let end = max(-insets.left, scroller.contentSize.width - scroller.bounds.width + insets.right)
                guard let margin = check.found(trailingMargin),
                      check.matches(abs(margin - (viewport.maxX - card.maxX)) <= 1),
                      check.matches(abs(end - scroller.contentOffset.x) <= 1) else { continue }
            }
            if viewport.minX < expected.minX - 1 {
                guard check.matches(appliedLeft > 0) else { continue }
            }
            if viewport.maxX > expected.maxX + 1 {
                guard check.matches(appliedRight > 0) else { continue }
            }
            guard check.matches(bounds.minX >= column.minX - 1),
                  check.matches(bounds.minX <= column.minX + 1),
                  check.matches(bounds.maxX >= column.maxX - 1),
                  check.matches(bounds.maxX <= column.maxX + 1),
                  check.matches(viewport.minX >= expected.minX - 1),
                  check.matches(viewport.minX <= expected.minX + 1),
                  check.matches(viewport.maxX >= expected.maxX - 1),
                  check.matches(viewport.maxX <= expected.maxX + 1),
                  check.matches(viewport.minX >= safe.minX - 1),
                  check.matches(viewport.maxX <= safe.maxX + 1),
                  let placement, let range,
                  check.matches(range.lowerBound > viewport.minX),
                  check.matches(range.upperBound < viewport.maxX) else { continue }
            return placement
        } while ContinuousClock.now < deadline
        if let failure = check.failedAt { XCTFail("Unmet layout condition", file: #filePath, line: failure) }
        if let failure = pixels.failedAt { XCTFail("Unmet chip position", file: #filePath, line: failure) }
        XCTFail("Selected chip did not settle inside its column for \(section)", file: #filePath, line: line)
        throw CancellationError()
    }

    private func pixelPlacement(
        _ range: ClosedRange<CGFloat>?, previous: ClosedRange<CGFloat>?, after preceding: Placement?,
        offset: CGFloat, section: VaultSidebarSection, card: CGRect, column: CGRect, check: inout GeometryCheck
    ) -> Placement? {
        guard let range = check.found(range),
              let previous = check.found(previous),
              check.matches(range == previous),
              check.matches(range.lowerBound > column.minX),
              check.matches(range.upperBound < column.maxX) else { return nil }
        if section == .allItems {
            let inset = range.lowerBound - card.minX
            guard check.matches(inset >= 16 - 1),
                  check.matches(inset <= 16 + 1) else { return nil }
        }
        if section == .trash {
            let inset = card.maxX - range.upperBound
            guard check.matches(inset >= 16 - 1),
                  check.matches(inset <= 16 + 1) else { return nil }
        }
        if let preceding {
            guard check.matches(abs(range.lowerBound + offset - preceding.contentEnd - 8) <= 1) else { return nil }
        }
        return Placement(card: card, contentEnd: range.upperBound + offset)
    }

    @MainActor
    private func descendant<T: UIView>(_ type: T.Type, in view: UIView, matching: (T) -> Bool) -> T? {
        guard !view.isHidden, view.alpha > 0 else { return nil }
        if let target = view as? T, matching(target) { return target }
        for child in view.subviews {
            if let target = descendant(type, in: child, matching: matching) { return target }
        }
        return nil
    }

    @MainActor
    private func selectedPixels(in strip: CGRect, window: UIWindow) throws -> ClosedRange<CGFloat>? {
        let image = UIGraphicsImageRenderer(bounds: strip).image { _ in
            XCTAssertTrue(window.drawHierarchy(in: window.bounds, afterScreenUpdates: true))
        }
        let source = try XCTUnwrap(image.cgImage)
        var pixels = [UInt8](repeating: 0, count: source.width * 4)
        try pixels.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(
                data: buffer.baseAddress, width: source.width, height: 1, bitsPerComponent: 8,
                bytesPerRow: source.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.draw(source, in: CGRect(x: 0, y: 0, width: CGFloat(source.width), height: 1))
        }
        let blue = (0..<source.width).filter { Int(pixels[$0 * 4 + 2]) - Int(pixels[$0 * 4]) > 100 }
        guard let first = blue.first, let last = blue.last else { return nil }
        return (strip.minX + CGFloat(first) / image.scale)...(strip.minX + CGFloat(last + 1) / image.scale)
    }
}

@MainActor
@Observable
private final class FilterTestTab {
    var selection: iOSTab = .vault
}
