import AppKit
import RealCoffeeKit
import SwiftUI
import Testing
@testable import RealCoffee

@MainActor
@Suite(.serialized)
struct VaultListLayoutTests {
    @Test(arguments: [CGFloat(240), CGFloat(290)])
    func compactRowsKeepLabelsFallbackAndSelectionAtSupportedWidths(_ width: CGFloat) async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        let suite = "VaultListLayoutTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = VaultSplitViewModel(userDefaults: defaults)
        let store = harness.store
        let login = TestFixtures.login(
            id: "login", name: String(repeating: "Atlas ", count: 30),
            username: "Preview", password: nil, uri: "https://missing.invalid", favorite: true
        )
        var note = TestFixtures.secureNote(id: "note", name: "Bravo", notes: "Concealed")
        note.reprompt = 1
        harness.engine.storedItems = [login, note] + (0..<12).map {
            TestFixtures.secureNote(id: "extra-\($0)", name: "Zulu \($0)", notes: nil)
        }
        _ = try await store.signIn(
            baseUrl: "https://vault.invalid", email: "test@example.invalid",
            masterPassword: harness.engine.expectedMasterPassword
        )
        model.bindNavigation(to: store)
        let menu = VaultMenuContext(store: store, model: model, state: VaultMenuState()) { true }
        menu.sort(by: .name)
        let displayed = model.filteredItems(in: store)
        let ids = displayed.map(\.id)
        let expectedOrder = ids.count == 14 && ids.prefix(2).elementsEqual([login.id, note.id])
        try #require(expectedOrder)
        let icon = store.websiteIconTarget(for: login)
        let target = try #require(icon)
        let fallback = await store.websiteIcon(for: target.version)
        #expect(fallback == nil)
        let selected: Set<String> = [login.id, note.id]
        menu.itemSelection(for: displayed).wrappedValue = selected
        let list = VaultItemList(store: store, splitViewModel: model, displayed: displayed, menu: menu)
        let size = CGSize(width: width, height: 168)
        let (window, host) = HostedView.mount(list.frame(width: size.width, height: size.height), size: size)
        defer { window.close() }

        let viewport = model.navigation.viewport
        let regular = try await measure(host, viewport: viewport, count: ids.count)
        menu.compactListBinding.wrappedValue = true
        let compact = try await measure(host, viewport: viewport, count: ids.count, shorterThan: regular)
        #expect(compact[0].height < regular[0].height)
        #expect(compact[1].height < regular[1].height)
        #expect(model.listSelection.ids == selected)
        #expect(model.navigation.viewport === viewport)

        let scroll = try #require(viewport.scrollView)
        let position = VaultViewport.Position(rowID: ids[2], offset: regular[0].height - 1)
        let restored = VaultViewport(restoring: position, store: store)
        restored.attach(scroll, rows: ids)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(restored.pending == nil)
        #expect(restored.position?.rowID == ids[2])
    }

    private struct HostedList: View {
        let menu: VaultMenuContext
        let withCommands: Bool

        var body: some View {
            VaultItemList(
                store: menu.store, splitViewModel: menu.model,
                displayed: menu.model.filteredItems(in: menu.store), menu: withCommands ? menu : nil
            )
        }
    }

    @Test(arguments: [true, false])
    func groupedRowsKeepSelectionAndCompactContentAcrossHeaders(_ withCommands: Bool) async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        let suite = "VaultListLayoutTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = VaultSplitViewModel(userDefaults: defaults)
        let store = harness.store
        let login = TestFixtures.login(id: "login", name: "Atlas", username: "Preview")
        var note = TestFixtures.secureNote(id: "note", name: "Bravo", notes: "Concealed")
        note.reprompt = 1
        harness.engine.storedItems = [login, note, TestFixtures.login(id: "outside", name: "Yankee")] + (0..<24).map {
            TestFixtures.secureNote(id: "extra-\($0)", name: "Zulu \($0)", notes: nil)
        }
        _ = try await store.signIn(
            baseUrl: "https://vault.invalid", email: "test@example.invalid",
            masterPassword: harness.engine.expectedMasterPassword
        )
        model.bindNavigation(to: store)
        let menu = VaultMenuContext(store: store, model: model, state: VaultMenuState()) { true }
        menu.sort(by: .name)
        menu.groupByTypeBinding.wrappedValue = true
        let selected: Set<String> = withCommands ? [login.id, note.id] : [note.id]
        menu.itemSelection(for: model.filteredItems(in: store)).wrappedValue = selected
        let size = CGSize(width: 290, height: 250)
        let list = HostedList(menu: menu, withCommands: withCommands)
        let (window, host) = HostedView.mount(list.frame(width: size.width, height: size.height), size: size)
        defer { window.close() }

        let indexes = withCommands ? IndexSet([1, 4]) : IndexSet(integer: 4)
        let table = try await mountedTable(in: host, model: model, count: 29, selected: indexes)
        let heights = [1, 2, 4].map { (row: $0, height: table.rect(ofRow: $0).height) }
        menu.compactListBinding.wrappedValue = true
        let compact = try await mountedTable(in: host, model: model, count: 29, selected: indexes, shorterThan: heights)
        let frames = accessibleFrames(in: host)
        func checkTitle(_ title: String, row: Int, location: SourceLocation = #_sourceLocation) throws {
            let frame = try #require(frames[title], sourceLocation: location)
            let bounds = window.convertToScreen(compact.convert(compact.rect(ofRow: row), to: nil))
            #expect(!frame.isEmpty && bounds.contains(frame), sourceLocation: location)
        }
        try checkTitle("Logins", row: 0)
        try checkTitle("Atlas", row: 1)
        try checkTitle("Yankee", row: 2)
        try checkTitle("Secure Notes", row: 3)
        try checkTitle("Bravo", row: 4)
        #expect(frames["Preview"] != nil)
        #expect(frames["Concealed"] == nil)
        #expect(model.listSelection.ids == selected)
        guard withCommands else {
            #expect(menu.rowTarget(for: [login.id])?.id == login.id)
            #expect(menu.rowTarget(for: [note.id])?.authorized == false)
            return
        }
        let batch = try #require(menu.batchTarget(for: [note.id]))
        #expect(batch.count == 2)
        #expect(menu.batchTarget(for: ["outside"])?.count == 1)
        #expect(menu.batchTarget(for: []) == nil)
        #expect(menu.rowTarget(for: []) == nil)
        #expect(model.navigation.viewport.position?.rowID == login.id)
        try await checkHistory(in: host, menu: menu, table: compact)
    }

    private func checkHistory(in host: NSView, menu: VaultMenuContext, table: NSTableView) async throws {
        let model = menu.model
        let list = try #require(model.navigation.viewport.scrollView)
        try #require(list.documentView === table)
        list.contentView.scroll(to: CGPoint(x: 0, y: table.rect(ofRow: 3).minY + 2))
        #expect(model.navigation.viewport.position?.rowID == "note")
        menu.go(to: .secureNotes)
        let notes = try await mountedTable(in: host, model: model, count: 26, selected: [])
        let noteList = try #require(model.navigation.viewport.scrollView)
        noteList.contentView.scroll(to: CGPoint(x: 0, y: notes.rect(ofRow: 10).minY + 3))
        let anchor = try #require(model.navigation.viewport.position?.rowID)
        #expect(anchor == "extra-8")
        menu.groupByTypeBinding.wrappedValue = false
        _ = try await mountedTable(in: host, model: model, count: 25, selected: [])
        #expect(model.navigation.viewport.position?.rowID == anchor)
        menu.navigate(.back)
        #expect(model.selectedSection == .allItems)
        #expect(model.listSelection.ids == ["login", "note"])
        let restored = model.filteredItems(in: menu.store)
        #expect(restored.prefix(2).map(\.id) == ["login", "note"])
        #expect(menu.itemSelection(for: restored).wrappedValue == ["login", "note"])
        _ = try await mountedTable(in: host, model: model, count: 27, selected: IndexSet([0, 1]))
        #expect(model.navigation.viewport.position?.rowID == "note")
        #expect(model.listSelection.ids == ["login", "note"])
        menu.groupByTypeBinding.wrappedValue = true
        _ = try await mountedTable(in: host, model: model, count: 29, selected: IndexSet([1, 4]))
        #expect(model.navigation.viewport.position?.rowID == "note")
        menu.navigate(.forward)
        _ = try await mountedTable(in: host, model: model, count: 26, selected: [])
        #expect(model.navigation.viewport.position?.rowID == anchor)
        let scroll = try #require(model.navigation.viewport.scrollView)
        let before = scroll.contentView.bounds.minY
        let missing = VaultViewport(restoring: .init(rowID: "removed", origin: 15), store: menu.store)
        let ids: [String?] = model.filteredItems(in: menu.store).map(\.id)
        missing.attach(scroll, rows: [nil] + ids)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(missing.pending == nil)
        #expect(scroll.contentView.bounds.minY == before)
    }

    private func mountedTable(
        in host: NSView, model: VaultSplitViewModel, count: Int, selected: IndexSet,
        shorterThan: [(row: Int, height: CGFloat)]? = nil, selectionLocation: SourceLocation = #_sourceLocation
    ) async throws -> NSTableView {
        func findTable(_ view: NSView) -> NSTableView? {
            if let table = view as? NSTableView { return table }
            for child in view.subviews {
                if let table = findTable(child) { return table }
            }
            return nil
        }
        var mounted: NSTableView?
        try await HostedView.wait(in: host) {
            guard let table = findTable(host) else { return #_sourceLocation }
            guard table.numberOfRows == count else { return #_sourceLocation }
            guard table.selectedRowIndexes == selected else { return selectionLocation }
            guard model.navigation.viewport.pending == nil else { return #_sourceLocation }
            if let shorterThan {
                for (row, height) in shorterThan {
                    guard table.rect(ofRow: row).height < height else { return #_sourceLocation }
                }
                let frames = accessibleFrames(in: host)
                guard frames["Logins"] != nil else { return #_sourceLocation }
                guard frames["Secure Notes"] != nil else { return #_sourceLocation }
                guard frames["Atlas"] != nil else { return #_sourceLocation }
                guard frames["Yankee"] != nil else { return #_sourceLocation }
                guard frames["Bravo"] != nil else { return #_sourceLocation }
                guard frames["Preview"] != nil else { return #_sourceLocation }
            }
            mounted = table
            return nil
        }
        return try #require(mounted)
    }

    private func measure(
        _ host: NSView, viewport: VaultViewport, count: Int, shorterThan previous: [CGRect]? = nil
    ) async throws -> [CGRect] {
        let window = try #require(host.window)
        var measured: [CGRect]?
        try await HostedView.wait(in: host) {
            guard let table = viewport.scrollView?.documentView as? NSTableView else { return #_sourceLocation }
            guard table.numberOfRows == count else { return #_sourceLocation }
            guard table.selectedRowIndexes == IndexSet(integersIn: 0..<2) else { return #_sourceLocation }
            let rows = (0..<2).map { window.convertToScreen(table.convert(table.rect(ofRow: $0), to: nil)) }
            if let previous {
                guard rows[0].height < previous[0].height else { return #_sourceLocation }
                guard rows[1].height < previous[1].height else { return #_sourceLocation }
            }
            let frames = accessibleFrames(in: host)
            guard let title = frames["Atlas"] else { return #_sourceLocation }
            guard let subtitle = frames["Preview"] else { return #_sourceLocation }
            guard let glyph = frames["Login"] else { return #_sourceLocation }
            guard let protectedTitle = frames["Bravo"] else { return #_sourceLocation }
            let bounds = window.convertToScreen(host.convert(host.bounds, to: nil))
            #expect(bounds.contains(rows[0]) && bounds.contains(rows[1]))
            #expect(frames["Concealed"] == nil)
            #expect(!title.isEmpty && !subtitle.isEmpty && !glyph.isEmpty && !protectedTitle.isEmpty)
            #expect(rows[0].contains(title) && rows[0].contains(subtitle) && rows[0].contains(glyph))
            #expect(rows[1].contains(protectedTitle))
            #expect(title.minY >= subtitle.maxY)
            #expect(glyph.maxX <= title.minX)
            #expect(rows[0].minY >= rows[1].maxY)
            measured = rows
            return nil
        }
        return try #require(measured)
    }

    @Test(arguments: [CGFloat(780), CGFloat(1000)])
    func mainWindowReleasesDetailSpaceWithoutMovingTheList(_ width: CGFloat) async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        let suite = "VaultListLayoutTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = VaultSplitViewModel(userDefaults: defaults)
        let store = harness.store
        harness.engine.storedItems = (0..<40).map { index in
            TestFixtures.login(id: "row-\(index)", name: "Atlas \(index)", notes: "Detail number \(index).")
        }
        _ = try await store.signIn(
            baseUrl: "https://vault.invalid", email: "test@example.invalid",
            masterPassword: harness.engine.expectedMasterPassword
        )
        model.bindNavigation(to: store)
        model.selectedSection = .logins
        model.searchQuery = "Atlas"
        model.usesCompactList = true
        model.groupsByType = true
        let displayed = model.filteredItems(in: store)
        try #require(displayed.count == 40)
        let first = displayed[10]
        let second = displayed[11]
        let original = try #require(first.notes)
        let replacement = try #require(second.notes)
        model.selectedItemId = first.id
        let size = CGSize(width: width, height: 520)
        let view = MainVaultView(store: store, splitViewModel: model).frame(width: width, height: size.height)
        let (window, host) = HostedView.mount(view, size: size, style: [.titled, .resizable])
        defer { window.close() }

        let markers = [original, replacement, "All Items", "No Matches", "Local security audit"]
        func frames() -> [String: CGRect] { accessibleFrames(in: host, markers: markers) }
        try await HostedView.wait(in: host) {
            guard model.presentation.menuState?.marker.window === window else { return #_sourceLocation }
            guard let table = model.navigation.viewport.scrollView?.documentView as? NSTableView else {
                return #_sourceLocation
            }
            guard table.numberOfRows == 41 else { return #_sourceLocation }
            guard table.selectedRowIndexes == IndexSet(integer: 11) else { return #_sourceLocation }
            guard frames()[original] != nil else { return #_sourceLocation }
            return nil
        }
        let owner = try #require(model.presentation.menuState)
        let menu = VaultMenuContext(store: store, model: model, state: owner) {
            owner.marker.window === window && window.attachedSheet == nil
        }
        let list = try #require(model.navigation.viewport.scrollView)
        let table = try #require(list.documentView as? NSTableView)
        try #require(table.numberOfRows == 41)
        try #require(window.makeFirstResponder(table))
        list.contentView.scroll(to: CGPoint(x: 0, y: table.rect(ofRow: 8).minY + 2))
        let anchor = try #require(model.navigation.viewport.position?.rowID)
        let narrow = list.contentView.bounds.width
        try #require(narrow > 0)
        let compactHeight = table.rect(ofRow: 11).height
        menu.toggleDetails?()
        try await HostedView.wait(in: host) {
            guard list.contentView.bounds.width > narrow + 120 else { return #_sourceLocation }
            let current = frames()
            guard current[original] == nil else { return #_sourceLocation }
            guard current["All Items"] != nil else { return #_sourceLocation }
            return nil
        }
        #expect(model.presentation.menuState === owner)
        #expect(window.firstResponder === table)
        #expect(table.selectedRowIndexes == IndexSet(integer: 11))
        #expect(model.navigation.viewport.position?.rowID == anchor)
        #expect(table.rect(ofRow: 11).height == compactHeight)
        #expect(frames()["All Items"] != nil)
        #expect(model.selectedSection == .logins)
        #expect(model.searchQuery == "Atlas")
        #expect(!menu.canNavigate(.back))
        menu.itemSelection(for: displayed).wrappedValue = [first.id, second.id]
        let batch = try #require(menu.batchTarget())
        menu.toggleDetails?()
        try await HostedView.wait(in: host) {
            guard list.contentView.bounds.width <= narrow + 1 else { return #_sourceLocation }
            guard table.selectedRowIndexes == IndexSet([11, 12]) else { return #_sourceLocation }
            return nil
        }
        #expect(model.navigation.viewport.position?.rowID == anchor)
        #expect(!menu.canApplyBatch(.trash, to: batch))
        #expect(menu.batchTarget()?.count == 2)
        menu.toggleDetails?()
        try await HostedView.wait(in: host) {
            guard list.contentView.bounds.width > narrow + 120 else { return #_sourceLocation }
            return nil
        }
        menu.itemSelection(for: displayed).wrappedValue = [second.id]
        menu.toggleDetails?()
        try await HostedView.wait(in: host) {
            guard frames()[replacement] != nil else { return #_sourceLocation }
            return nil
        }
        #expect(frames()[original] == nil)
        #expect(menu.visibleDetail?.id == second.id)
        #expect(model.groupsByType && model.usesCompactList)
        menu.toggleDetails?()
        menu.searchBinding.wrappedValue = "Unmatched"
        try await HostedView.wait(in: host) {
            guard frames()["No Matches"] != nil else { return #_sourceLocation }
            return nil
        }
        #expect(frames()[replacement] == nil)
        menu.go(to: .watchtower)
        try await HostedView.wait(in: host) {
            guard frames()["Local security audit"] != nil else { return #_sourceLocation }
            return nil
        }
        #expect(!model.presentation.showsDetails)
        menu.watchtowerAction(for: first.id)()
        try await HostedView.wait(in: host) {
            guard frames()[original] != nil else { return #_sourceLocation }
            return nil
        }
        #expect(menu.visibleDetail?.id == first.id)
    }

    @Test
    func passwordHistoryScrollsTheMountedDetailTwiceWithoutRevealingOrCopying() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        let store = harness.store
        let previous = UUID().uuidString
        var item = TestFixtures.login(
            id: "history", name: "Atlas", password: nil, notes: String(repeating: "Synthetic note\n", count: 60)
        )
        item.passwordHistory = [FfiVaultPasswordHistory(password: previous, lastUsedDate: nil)]
        harness.engine.storedItems = [item]
        _ = try await store.signIn(
            baseUrl: "https://vault.invalid", email: "test@example.invalid",
            masterPassword: harness.engine.expectedMasterPassword
        )
        let suite = "VaultListLayoutTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = VaultSplitViewModel(userDefaults: defaults)
        model.bindNavigation(to: store)
        model.selectedItemId = item.id
        let menu = VaultMenuContext(store: store, model: model, state: VaultMenuState()) { true }
        model.presentation.menuState = menu.state
        let size = CGSize(width: 520, height: 320)
        let view = ItemDetailView(store: store, splitViewModel: model, item: item)
            .environment(\.vaultCopyContext, menu)
            .background {
                VaultWindowMarker(marker: menu.state.marker)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .frame(width: size.width, height: size.height)
        let (window, host) = HostedView.mount(view, size: size)
        defer { window.close() }

        func detailScroll(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, scroll.documentView?.bounds.height ?? 0 > size.height * 2 {
                return scroll
            }
            for child in view.subviews {
                if let scroll = detailScroll(in: child) { return scroll }
            }
            return nil
        }
        let mask = "••••••••••••"
        let row = "Previous password"
        func frames() -> [String: CGRect] { accessibleFrames(in: host, markers: ["Atlas", mask, row, previous]) }
        let target = try #require(menu.target(id: model.selectedItemId))
        try await HostedView.wait(in: host) {
            guard detailScroll(in: host) != nil else { return #_sourceLocation }
            guard menu.state.marker.window === window else { return #_sourceLocation }
            guard menu.state.passwordHistory != nil else { return #_sourceLocation }
            guard menu.passwordHistoryAction(on: target) != nil else { return #_sourceLocation }
            return nil
        }
        let scroll = try #require(detailScroll(in: host))
        let top = scroll.contentView.bounds.origin
        let viewport = window.convertToScreen(scroll.convert(scroll.bounds, to: nil))
        let copies = harness.pasteboard.changeCount
        let writes = harness.engine.localChangeCount()
        let jump = try #require(menu.passwordHistoryAction(on: target))
        for _ in 0..<2 {
            try await HostedView.wait(in: host) {
                let current = frames()
                guard let title = current["Atlas"] else { return #_sourceLocation }
                guard !title.isEmpty else { return #_sourceLocation }
                guard viewport.contains(title) else { return #_sourceLocation }
                guard !viewport.intersects(current[row] ?? .null) else { return #_sourceLocation }
                guard !viewport.intersects(current[mask] ?? .null) else { return #_sourceLocation }
                return nil
            }
            jump()
            try await HostedView.wait(in: host) {
                let current = frames()
                guard let label = current[row] else { return #_sourceLocation }
                guard let concealed = current[mask] else { return #_sourceLocation }
                guard !label.isEmpty else { return #_sourceLocation }
                guard !concealed.isEmpty else { return #_sourceLocation }
                guard viewport.contains(label) else { return #_sourceLocation }
                guard viewport.contains(concealed) else { return #_sourceLocation }
                return nil
            }
            let masked = frames()[previous] == nil
            #expect(masked)
            #expect(scroll.contentView.bounds.origin != top)
            #expect(harness.pasteboard.changeCount == copies)
            #expect(harness.engine.localChangeCount() == writes)
            scroll.contentView.scroll(to: top)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    private func accessibleFrames(in host: NSView, markers: [String] = []) -> [String: CGRect] {
        var frames: [String: CGRect] = [:]
        for element in HostedView.elements(in: host) {
            let value = element.accessibilityValue()
            let strings = [
                element.accessibilityLabel(), element.accessibilityTitle(), value as? String,
                (value as? NSAttributedString)?.string,
            ].compactMap { $0 }
            for marker in markers where strings.contains(where: { $0.contains(marker) }) {
                frames[marker] = element.accessibilityFrame()
            }
            if let label = element as? NativeLabel.Field, let title = label.accessibilityValue(),
               title == "Logins" || title == "Secure Notes" {
                frames[title] = label.accessibilityFrame()
            }
            guard element.accessibilityRole() == .staticText || element.accessibilityRole() == .image else { continue }
            for marker in ["Atlas", "Preview", "Login", "Bravo", "Concealed", "Yankee"] {
                if strings.contains(where: { $0.contains(marker) }) { frames[marker] = element.accessibilityFrame() }
            }
        }
        return frames
    }
}
