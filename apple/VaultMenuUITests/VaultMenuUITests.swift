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

    private func hasFocus(_ expected: MenuEvidence.Front) -> Bool {
        guard window.exists, window.title == run.title, app.state == .runningForeground,
              let receipt = try? run.focus(), receipt.front == expected,
              let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier == receipt.process,
              front.bundleIdentifier == "io.damao.realcoffee.dev.vault-menu"
        else { return false }
        return true
    }

    private func wait(for condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw Failure.timeout }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func press(_ key: String, _ modifiers: XCUIElement.KeyModifierFlags, in scope: MenuEvidence.Front) throws {
        guard hasFocus(scope) else { throw Failure.focus }
        app.typeKey(key, modifierFlags: modifiers)
    }

    private func click(
        _ element: XCUIElement,
        in scope: MenuEvidence.Front = .main,
        secondary: Bool = false
    ) throws {
        guard element.waitForExistence(timeout: 5), element.isEnabled, element.isHittable else {
            throw Failure.unsafe
        }
        let frame = element.frame
        guard !frame.isEmpty, hasFocus(scope), element.frame == frame, element.isHittable else {
            throw Failure.focus
        }
        if secondary {
            guard window.frame.contains(frame) else { throw Failure.unsafe }
            element.rightClick()
        } else {
            element.click()
        }
    }

    private func choose(_ title: String) async throws {
        let match = NSPredicate(format: "title == %@ OR label == %@", title, title)
        let query = app.descendants(matching: .menuItem).matching(match)
        var choice: XCUIElement?
        try await wait {
            let visible = query.allElementsBoundByAccessibilityElement.filter { $0.isEnabled && $0.isHittable }
            if visible.count == 1 { choice = visible.first }
            return choice != nil
        }
        guard let choice else { throw Failure.ambiguous }
        try click(choice)
    }

    private func cancelSheet(_ kind: String) async throws {
        try await wait { hasFocus(.sheet) && run.reached(kind) }
        try press("n", [.command, .shift], in: .sheet)
        guard !run.reached("folder-requested") else { throw Failure.unsafe }
        try click(app.sheets.buttons["Cancel"], in: .sheet)
        try await wait { hasFocus(.main) && !app.sheets.firstMatch.exists }
        guard !run.reached("folder-requested") else { throw Failure.unsafe }
    }

    private func trashFromMenu(_ button: String) async throws {
        try click(app.menuBars.firstMatch.menuBarItems["Item"])
        try await choose("Move to Trash…")
        try await wait { hasFocus(.sheet) }
        try click(app.sheets.buttons[button], in: .sheet)
        try await wait { hasFocus(.main) && !app.sheets.firstMatch.exists }
    }

    func exercise() async throws {
        try await wait { run.reached("fixture-ready") && hasFocus(.main) }
        run.mark("focused")
        let bar = app.menuBars.firstMatch
        try click(bar.menuBarItems["Vault"])
        try await choose("New Item")
        try await cancelSheet("contextual-note")
        run.mark("menu-click")
        try await wait { run.reached("menu-order") && run.reached("native-keys") }

        let new = window.descendants(matching: .any).matching(identifier: "VaultNewItem").firstMatch
        try click(new)
        try await choose("Card")
        try await cancelSheet("toolbar-card")
        run.mark("toolbar-click")

        let match = NSPredicate(format: "value == %@ OR label == %@ OR title == %@", "Berry", "Berry", "Berry")
        let row = window.staticTexts.matching(match)
        guard row.count == 1, run.reached("first-selected") else { throw Failure.ambiguous }
        try click(row.element, secondary: true)
        try await choose("Add to Favorites")
        try await wait { run.reached("favorite-on-second-only") }
        run.mark("secondary-click")

        let first = NSPredicate(format: "value == %@ OR label == %@ OR title == %@", "Apricot", "Apricot", "Apricot")
        let rows = window.staticTexts.matching(first).allElementsBoundByAccessibilityElement
        guard let firstRow = rows.filter(\.isHittable).min(by: { $0.frame.minX < $1.frame.minX }) else {
            throw Failure.unsafe
        }
        try click(firstRow)
        try await trashFromMenu("Cancel")
        guard try run.focus().trashCalls == 0 else { throw Failure.unsafe }
        run.mark("trash-cancelled")
        try await trashFromMenu("Move to Trash")
        try await wait { run.reached("first-trashed") && (try? run.focus().trashCalls) == 1 }
        run.mark("trash-confirmed")

        try press(",", .command, in: .main)
        try await wait { hasFocus(.settings) }
        try press("n", [.command, .shift], in: .settings)
        try press("w", .command, in: .settings)
        try await wait { hasFocus(.main) }
        guard !run.reached("folder-requested") else { throw Failure.unsafe }
        run.mark("settings-focus")

        try press("f", [.command, .control], in: .main)
        try await wait { hasFocus(.main) && (try? run.focus().fullScreen) == true }
        try press("n", [.command, .shift], in: .main)
        try await wait { hasFocus(.sheet) && run.reached("folder-requested") }
        try click(app.sheets.buttons["Cancel"], in: .sheet)
        try await wait { hasFocus(.main) && !app.sheets.firstMatch.exists }
        try press("f", [.command, .control], in: .main)
        try await wait { hasFocus(.main) && (try? run.focus().fullScreen) == false }
        run.mark("full-screen")

        try press("l", .command, in: .main)
        try await wait { hasFocus(.main) && run.reached("locked") }
        try click(bar.menuBarItems["Vault"])
        let disabled = bar.menuBarItems["Vault"].menuItems["New Item"]
        guard disabled.waitForExistence(timeout: 5), !disabled.isEnabled, hasFocus(.main) else { throw Failure.unsafe }
        app.typeKey(.escape, modifierFlags: [])
        guard try run.focus().trashCalls == 1 else { throw Failure.unsafe }
        run.mark("locked-commands")
    }
}
