import AppKit
import XCTest

final class VaultMenuUITests: XCTestCase {
    @MainActor
    func testVaultCommands() async throws {
        continueAfterFailure = false
        let environment = ProcessInfo.processInfo.environment
        let executable = try XCTUnwrap(Bundle.main.executableURL)
        let run = try XCTUnwrap(MenuEvidence(environment: environment, executable: executable))
        for key in Array(MenuEvidence.requirements.keys) + ["RUNNER_TEMP", "RC_VAULT_MENU_DIRECTORY"] {
            var missing = environment
            missing.removeValue(forKey: key)
            XCTAssertNil(MenuEvidence(environment: missing, executable: executable))
        }
        var local = environment
        local["RUNNER_ENVIRONMENT"] = "self-hosted"
        XCTAssertNil(MenuEvidence(environment: local, executable: executable))
        XCTAssertNil(MenuEvidence(environment: environment, executable: URL(filePath: "/Applications/Other")))
        run.mark("guarded")

        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launchEnvironment = environment.filter { key, _ in
            MenuEvidence.requirements[key] != nil || key == "RUNNER_TEMP" || key == "RC_VAULT_MENU_DIRECTORY"
        }
        addTeardownBlock {
            let terminated = await MainActor.run {
                app.terminate()
                return app.wait(for: .notRunning, timeout: 5)
            }
            XCTAssertTrue(terminated)
            if terminated { run.mark("terminated") }
        }
        app.launch()
        let window = app.windows[run.title]
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        let controls = MenuControls(run: run, app: app, window: window)
        try await controls.exercise()
    }
}

@MainActor
private struct MenuControls {
    enum Failure: Error {
        case focus, ambiguous, unsafe, timeout
    }

    let run: MenuEvidence
    let app: XCUIApplication
    let window: XCUIElement

    private func hasFocus(
        _ expected: MenuEvidence.Front,
        matching check: (MenuEvidence.Focus) -> Bool = { _ in true }
    ) -> Bool {
        guard window.exists, window.title == run.title, app.state == .runningForeground,
              let receipt = try? run.focus(), receipt.front == expected, check(receipt),
              let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier == receipt.process,
              front.bundleIdentifier == "io.damao.realcoffee.dev.vault-menu"
        else { return false }
        return true
    }

    private func wait(
        _ stage: String,
        line: UInt = #line,
        detail: () -> String = { "pending" },
        for condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                let receipt = try? run.focus()
                let front = receipt?.front.rawValue ?? "missing"
                let items = receipt?.items.rawValue ?? "missing"
                let screen = receipt?.screen.rawValue ?? "missing"
                XCTFail("Menu wait \(stage) \(detail()) \(front) \(items) \(screen)", line: line)
                throw Failure.timeout
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func press(
        _ key: String, _ modifiers: XCUIElement.KeyModifierFlags,
        in scope: MenuEvidence.Front,
        matching check: (MenuEvidence.Focus) -> Bool = { _ in true }
    ) throws {
        guard hasFocus(scope, matching: check) else { throw Failure.focus }
        app.typeKey(key, modifierFlags: modifiers)
    }

    private func click(
        _ element: XCUIElement,
        in scope: MenuEvidence.Front = .main,
        secondary: Bool = false,
        matching check: (MenuEvidence.Focus) -> Bool = { _ in true }
    ) throws {
        guard element.waitForExistence(timeout: 5), element.isEnabled, element.isHittable else {
            throw Failure.unsafe
        }
        let frame = element.frame
        guard !frame.isEmpty, element.frame == frame, element.isEnabled, element.isHittable,
              hasFocus(scope, matching: check) else {
            throw Failure.focus
        }
        if secondary {
            guard window.frame.contains(frame) else { throw Failure.unsafe }
            element.rightClick()
        } else {
            element.click()
        }
    }

    private func uniqueControl(
        _ query: XCUIElementQuery, stage: String,
        exposed: (XCUIElement) -> Bool = { _ in true }
    ) async throws -> XCUIElement {
        var choice: XCUIElement?
        var detail = "missing"
        try await wait(stage, detail: { detail }) {
            let matches = query.allElementsBoundByAccessibilityElement
            let visible = matches.filter(\.isHittable)
            guard visible.count == 1, let element = visible.first else {
                detail = matches.isEmpty ? "missing" : "hidden"
                if visible.count > 1 { detail = "ambiguous" }
                return false
            }
            guard element.isEnabled else {
                detail = "disabled"
                return false
            }
            guard exposed(element) else {
                detail = "hidden"
                return false
            }
            choice = element
            return true
        }
        guard let choice else { throw Failure.ambiguous }
        return choice
    }

    private func choose(
        _ title: String, stage: String,
        in owner: XCUIElement? = nil,
        matching check: (MenuEvidence.Focus) -> Bool = { _ in true }
    ) async throws {
        let match = NSPredicate(format: "title == %@ OR label == %@", title, title)
        let query = (owner ?? app).descendants(matching: .menuItem).matching(match)
        let choice = try await uniqueControl(query, stage: stage)
        try click(choice, matching: check)
    }

    private func cancelSheet(_ kind: String) async throws {
        try await wait("editor-open") { hasFocus(.editor) && run.reached(kind) }
        try press("n", [.command, .shift], in: .editor)
        guard !run.reached("folder-requested") else { throw Failure.unsafe }
        try click(app.sheets.buttons["Cancel"], in: .editor)
        try await wait("editor-close") { hasFocus(.main) && !app.sheets.firstMatch.exists }
        guard !run.reached("folder-requested") else { throw Failure.unsafe }
    }

    private func descendants(of owner: XCUIElement, types: [XCUIElement.ElementType]) -> XCUIElementQuery {
        let predicate = NSPredicate(format: "elementType IN %@", types.map(\.rawValue) as NSArray)
        return owner.descendants(matching: .any).matching(predicate)
    }

    private func trashFromMenu(confirm: Bool) async throws {
        let prior = confirm ? 1 : 0
        let stage = confirm ? "confirm" : "cancel"
        let ready: (MenuEvidence.Focus) -> Bool = {
            $0.items == .ready && $0.trashPrompts == prior && $0.trashCalls == 0
        }
        try await wait("\(stage)-selection") { hasFocus(.main, matching: ready) }
        let item = app.menuBars.firstMatch.menuBarItems["Item"]
        try click(item, matching: ready)
        try await choose("Move to Trash…", stage: "\(stage)-command", in: item, matching: ready)
        let presented: (MenuEvidence.Focus) -> Bool = {
            $0.items == .ready && $0.trashPrompts == prior + 1 && $0.trashCalls == 0
        }
        try await wait("\(stage)-open") { hasFocus(.trash, matching: presented) }
        let button = confirm ? "Move to Trash" : "Cancel"
        let panels = descendants(of: app, types: [.sheet, .alert, .dialog])
        let match = NSPredicate(format: "title == %@ OR label == %@", button, button)
        let choice = try await uniqueControl(panels.buttons.matching(match), stage: "\(stage)-button")
        try click(choice, in: .trash, matching: presented)
        try await wait("\(stage)-close") {
            hasFocus(.main) && !app.sheets.firstMatch.exists && !panels.firstMatch.exists
        }
    }

    private func revealMenuBar(matching ready: (MenuEvidence.Focus) -> Bool) throws {
        let frame = window.frame
        let edge = window.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0))
        let point = edge.screenPoint
        guard !frame.isEmpty, frame.origin == .zero, frame.contains(point), point.y == frame.minY,
              window.isHittable, window.frame == frame, edge.screenPoint == point,
              hasFocus(.main, matching: { ready($0) && $0.fullScreenBounds == frame })
        else { throw Failure.unsafe }
        edge.hover()
    }

    private func chooseScreenCommand(entering: Bool) async throws {
        let stage = entering ? "screen-enter" : "screen-exit"
        let command: MenuEvidence.ScreenCommand = entering ? .enter : .exit
        let title = entering ? MenuEvidence.ScreenCommand.enterTitle : MenuEvidence.ScreenCommand.exitTitle
        let previous: MenuEvidence.Screen = entering ? .windowed : .entered
        let ready: (MenuEvidence.Focus) -> Bool = {
            $0.screen == previous && $0.fullScreen == !entering
                && $0.screenCommand != .inactive && $0.screenCommand != .unsupported
                && $0.items == .trashed && $0.trashPrompts == 2 && $0.trashCalls == 1
        }
        let authorized: (MenuEvidence.Focus) -> Bool = { ready($0) && $0.screenCommand == command }
        let detail = { (try? run.focus().screenCommand.rawValue) ?? "missing" }
        var step = "window"
        do {
            try await wait("\(stage)-window", detail: detail) { hasFocus(.main, matching: ready) }
            let viewMenus = app.menuBars.menuBarItems.matching(identifier: "View")
            if !entering {
                let menu = viewMenus.firstMatch
                let visible = try run.focus().menuBarVisible
                if !visible || !menu.exists || menu.frame.minY < 0 || !menu.isHittable {
                    step = "edge"
                    try revealMenuBar(matching: ready)
                }
            }
            step = "view"
            let view = try await uniqueControl(viewMenus, stage: "\(stage)-view") { element in
                let frame = element.frame
                return !frame.isEmpty && frame.minY >= 0
            }
            try click(view, matching: ready)
            step = "target"
            try await wait("\(stage)-target", detail: detail) { hasFocus(.main, matching: authorized) }
            step = "command"
            try await choose(title, stage: "\(stage)-command", in: view, matching: authorized)
        } catch Failure.timeout {
            throw Failure.timeout
        } catch {
            XCTFail("Menu input \(stage) \(step)")
            throw error
        }
    }

    private func transitionStatus(entering: Bool) -> String {
        guard let receipt = try? run.focus() else { return "missing" }
        let destination: MenuEvidence.Screen = entering ? .entered : .exited
        if receipt.screen != destination {
            return receipt.fullScreen == entering ? "notification" : "unchanged"
        }
        return receipt.fullScreen == entering ? "focus" : "style"
    }

    func exercise() async throws {
        try await wait("launch") { run.reached("fixture-ready") && hasFocus(.main) }
        run.mark("focused")
        let bar = app.menuBars.firstMatch
        try click(bar.menuBarItems["Vault"])
        try await choose("New Item", stage: "new-item")
        try await cancelSheet("contextual-note")
        run.mark("menu-click")
        try await wait("native-menus") { run.reached("menu-order") && run.reached("native-keys") }

        let new = window.descendants(matching: .any).matching(identifier: "VaultNewItem").firstMatch
        try click(new)
        try await choose("Card", stage: "new-card")
        try await cancelSheet("toolbar-card")
        run.mark("toolbar-click")

        let match = NSPredicate(format: "value == %@ OR label == %@ OR title == %@", "Berry", "Berry", "Berry")
        let row = window.staticTexts.matching(match)
        guard row.count == 1, run.reached("first-selected") else { throw Failure.ambiguous }
        try click(row.element, secondary: true) { $0.items == .initial }
        try await choose("Add to Favorites", stage: "favorite-command")
        try await wait("favorite-write") {
            run.reached("favorite-on-second-only") && hasFocus(.main) { $0.items == .ready || $0.items == .favorite }
        }
        run.mark("secondary-click")

        let first = NSPredicate(format: "value == %@ OR label == %@ OR title == %@", "Apricot", "Apricot", "Apricot")
        let rows = descendants(of: window, types: [.tableRow, .outlineRow])
        let firstRow = try await uniqueControl(rows.staticTexts.matching(first), stage: "first-row")
        guard window.frame.contains(firstRow.frame) else { throw Failure.unsafe }
        try click(firstRow) { $0.items == .ready || $0.items == .favorite }
        try await trashFromMenu(confirm: false)
        let cancelled = try run.focus()
        guard cancelled.items == .ready, cancelled.trashPrompts == 1, cancelled.trashCalls == 0 else {
            throw Failure.unsafe
        }
        run.mark("trash-cancelled")
        try await trashFromMenu(confirm: true)
        try await wait("trash-write") {
            run.reached("first-trashed") && hasFocus(.main) {
                $0.items == .trashed && $0.trashPrompts == 2 && $0.trashCalls == 1
            }
        }
        run.mark("trash-confirmed")

        try press(",", .command, in: .main)
        try await wait("settings-open") { hasFocus(.settings) }
        try press("n", [.command, .shift], in: .settings)
        try press("w", .command, in: .settings)
        try await wait("settings-close") { hasFocus(.main) }
        guard !run.reached("folder-requested") else { throw Failure.unsafe }
        run.mark("settings-focus")

        let entered: (MenuEvidence.Focus) -> Bool = { $0.screen == .entered && $0.fullScreen }
        let exited: (MenuEvidence.Focus) -> Bool = { $0.screen == .exited && !$0.fullScreen }
        try await chooseScreenCommand(entering: true)
        try await wait("screen-enter", detail: { transitionStatus(entering: true) }) {
            hasFocus(.main, matching: entered)
        }
        guard !run.reached("folder-requested") else { throw Failure.unsafe }
        try press("n", [.command, .shift], in: .main, matching: entered)
        try await wait("folder-open") { hasFocus(.folder, matching: entered) && run.reached("folder-requested") }
        try click(app.sheets.buttons["Cancel"], in: .folder, matching: entered)
        try await wait("folder-close") { hasFocus(.main, matching: entered) && !app.sheets.firstMatch.exists }
        try await chooseScreenCommand(entering: false)
        try await wait("screen-exit", detail: { transitionStatus(entering: false) }) {
            hasFocus(.main, matching: exited)
        }
        run.mark("full-screen")

        try press("l", .command, in: .main, matching: exited)
        let locked: (MenuEvidence.Focus) -> Bool = {
            exited($0) && $0.items == .locked && $0.trashPrompts == 2 && $0.trashCalls == 1
        }
        try await wait("lock") { hasFocus(.main, matching: locked) && run.reached("locked") }
        try click(bar.menuBarItems["Vault"], matching: locked)
        let disabled = bar.menuBarItems["Vault"].menuItems["New Item"]
        guard disabled.waitForExistence(timeout: 5), !disabled.frame.isEmpty, !disabled.isEnabled,
              hasFocus(.main, matching: locked) else { throw Failure.unsafe }
        app.typeKey(.escape, modifierFlags: [])
        guard hasFocus(.main, matching: locked), try run.focus().trashCalls == 1 else { throw Failure.unsafe }
        run.mark("locked-commands")
    }
}
