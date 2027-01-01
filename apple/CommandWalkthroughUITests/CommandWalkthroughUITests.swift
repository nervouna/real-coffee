import AppKit
import XCTest

final class CommandWalkthroughUITests: XCTestCase {
    @MainActor
    func testIntegratedCommands() async throws {
        continueAfterFailure = false
        let environment = ProcessInfo.processInfo.environment
        let executable = try XCTUnwrap(Bundle.main.executableURL)
        let run = try XCTUnwrap(CommandRun(environment, executable: executable, role: .runner))
        for key in run.environment.keys {
            var missing = environment
            missing.removeValue(forKey: key)
            XCTAssertNil(CommandRun(missing, executable: executable, role: .runner))
        }
        for (key, value) in [
            ("GITHUB_EVENT_NAME", "push"), ("GITHUB_BASE_REF", "other"),
            ("GITHUB_HEAD_REF", "751-Mac-command-walkthrough"), ("RUNNER_ENVIRONMENT", "self-hosted"),
            ("GITHUB_RUN_ATTEMPT", "000"), ("RC_COMMAND_INPUT", "local"),
            ("GITHUB_SHA", String(repeating: "0", count: 40)),
            ("RC_COMMAND_ROOT", run.root.appending(path: "other").path),
        ] {
            var invalid = environment
            invalid[key] = value
            XCTAssertNil(CommandRun(invalid, executable: executable, role: .runner))
        }
        XCTAssertNil(CommandRun(environment, executable: executable, role: .host))
        XCTAssertNil(CommandRun(environment, executable: executable.appendingPathExtension("other"), role: .runner))
        XCTAssertFalse(run.acceptsCaller(ProcessInfo.processInfo.processIdentifier, role: .host))
        let request = CommandRequest(step: .ready)
        let sample = CommandReceipt(request: request, process: 12, main: 4, key: 4, time: 1)
        XCTAssertTrue(sample.accepts(request, process: 12, main: 4, now: 2))
        XCTAssertFalse(sample.isFresh(at: 0))
        XCTAssertTrue(sample.isFresh(at: 500_000_000))
        XCTAssertFalse(sample.isFresh(at: 500_000_001))
        XCTAssertFalse(sample.accepts(request, process: 13, main: 4, now: 2))
        XCTAssertFalse(sample.accepts(request, process: 12, main: 5, now: 2))
        let wrongWindow = CommandReceipt(request: request, process: 12, main: 4, key: 5, time: 1)
        XCTAssertFalse(wrongWindow.accepts(request, process: 12, main: 4, now: 2))
        XCTAssertFalse(sample.accepts(request, process: 12, main: 4, now: 1_000_000_001))
        XCTAssertFalse(sample.accepts(CommandRequest(step: .ready), process: 12, main: 4, now: 2))
        let unfocused = CommandReceipt(request: request, process: 12, main: 4, key: nil, time: 1)
        XCTAssertFalse(unfocused.accepts(request, process: 12, main: 4, now: 2))
        let editing = CommandRequest(step: .draftNamed)
        let sheet = CommandReceipt(request: editing, process: 12, main: 4, key: 5, time: 1)
        XCTAssertTrue(sheet.accepts(editing, process: 12, main: 4, panel: 5, now: 2))
        XCTAssertFalse(sheet.accepts(editing, process: 12, main: 4, panel: 6, now: 2))
        XCTAssertFalse(sheet.accepts(editing, process: 12, main: 4, panel: 5, now: 500_000_001))
        var row = sample
        let rect = CGRect(x: 50, y: 80, width: 44, height: 20)
        XCTAssertFalse(row.matchesRow(rect))
        row.rowFrame = rect
        XCTAssertTrue(row.matchesRow(rect))
        XCTAssertFalse(row.matchesRow(rect.offsetBy(dx: 0, dy: 18)))
        XCTAssertFalse(row.matchesRow(.zero))
        try run.record("guarded")

        let app = XCUIApplication(url: run.host)
        guard app.state == .notRunning, run.hosts.isEmpty else { throw TrialFailure.identity }
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launchEnvironment = run.environment
        app.launchEnvironment["RC_COMMAND_CALLER"] = String(ProcessInfo.processInfo.processIdentifier)
        addTeardownBlock {
            let terminated = await MainActor.run {
                let hosts = run.hosts
                if hosts.count == 1, let host = hosts.first, run.isFixture(host) {
                    app.terminate()
                }
                guard app.wait(for: .notRunning, timeout: 6), run.hosts.isEmpty else { return false }
                NSPasteboard(name: .init(rawValue: run.title)).releaseGlobally()
                return true
            }
            XCTAssertTrue(terminated)
            if terminated { try run.record("terminated") }
        }
        app.launch()
        do {
            try await CommandTrial(app: app, run: run).exercise()
        } catch let failure as TrialFailure {
            try run.write(failure.rawValue, to: "failure")
            throw failure
        }
    }
}

private enum TrialFailure: String, Error {
    case identity, focus, control, timeout, window, foreground, receipt, bounds, ambiguous, disabled, hidden
    case missing, sheet, name, changed, elapsed, expired, rowLabel, rowBounds, rowDuplicate, rowContainer
    case table, hitPoint
}

@MainActor
private final class CommandTrial {
    private let app: XCUIApplication
    private let run: CommandRun
    private let fixture: NSRunningApplication
    private let window: XCUIElement
    private var mainNumber: Int?
    private var panelNumber: Int?
    private var rowReceipt: CommandReceipt?

    init(app: XCUIApplication, run: CommandRun) throws {
        let hosts = run.hosts
        guard hosts.count == 1, let host = hosts.first, run.isFixture(host) else { throw TrialFailure.identity }
        self.app = app
        self.run = run
        fixture = host
        window = app.windows[run.title]
        guard window.exists || window.waitForExistence(timeout: 10) else { throw TrialFailure.focus }
    }

    private func check(
        _ step: CommandStep, menu: String? = nil, controlIsCurrent: (() -> Bool)? = nil
    ) async throws {
        try run.write(step.rawValue, to: "stage")
        guard let snapshot = try? window.snapshot(), snapshot.title == run.title,
              app.windows.matching(NSPredicate(format: "title == %@", run.title)).count == 1
        else { throw TrialFailure.window }
        let deadline = ContinuousClock.now + .seconds(8)
        guard app.state == .runningForeground else { throw TrialFailure.foreground }
        try await confirmFocus(step, menu: menu, deadline: deadline)
        if let controlIsCurrent {
            guard app.state == .runningForeground else { throw TrialFailure.foreground }
            guard controlIsCurrent() else { throw TrialFailure.changed }
            let validUntil = ContinuousClock.now + .milliseconds(500)
            try await confirmFocus(step, menu: menu, deadline: min(validUntil, deadline))
        }
    }

    private func confirmFocus(
        _ step: CommandStep, menu: String?, deadline: ContinuousClock.Instant
    ) async throws {
        let request = CommandRequest(step: step, menu: menu)
        try run.write(request, to: "request")
        while ContinuousClock.now < deadline {
            if let reply: CommandReceipt = run.read("receipt"), reply.request == request {
                guard run.hosts.count == 1, run.isFixture(fixture), run.isArmed else {
                    throw TrialFailure.identity
                }
                guard fixture.isActive, NSWorkspace.shared.frontmostApplication == fixture else {
                    throw TrialFailure.focus
                }
                guard ContinuousClock.now < deadline else { throw TrialFailure.elapsed }
                let now = DispatchTime.now().uptimeNanoseconds
                guard reply.isFresh(at: now) else { throw TrialFailure.expired }
                guard reply.accepts(
                    request, process: fixture.processIdentifier, main: mainNumber, panel: panelNumber, now: now
                ) else { throw TrialFailure.receipt }
                rowReceipt = step.rowTitle == nil ? nil : reply
                mainNumber = reply.main
                panelNumber = step.usesMainWindow ? nil : reply.key
                return
            }
            try await Task.sleep(for: .milliseconds(30))
        }
        throw TrialFailure.timeout
    }

    private func key(_ key: String, _ modifiers: XCUIElement.KeyModifierFlags, at step: CommandStep) async throws {
        try await check(step)
        app.typeKey(key, modifierFlags: modifiers)
    }

    private func text(_ title: String) -> NSPredicate {
        NSPredicate(format: "title == %@ OR label == %@ OR value == %@", title, title, title)
    }

    private func present(_ query: XCUIElementQuery) -> Bool {
        let element = query.firstMatch
        return element.exists || element.waitForExistence(timeout: 5)
    }

    @discardableResult
    private func click(
        _ query: XCUIElementQuery, at step: CommandStep, menu: String? = nil
    ) async throws -> XCUIElement {
        try await check(step, menu: menu)
        guard present(query) else { throw TrialFailure.missing }
        let matches = query.allElementsBoundByAccessibilityElement
        guard matches.count == 1, let element = matches.first else { throw TrialFailure.ambiguous }
        let snapshot = try element.snapshot()
        guard snapshot.isEnabled else { throw TrialFailure.disabled }
        guard element.isHittable else { throw TrialFailure.hidden }
        let frame = snapshot.frame
        guard !frame.isEmpty else { throw TrialFailure.bounds }
        if element.elementType != .menuBarItem && element.elementType != .menuItem {
            guard window.frame.contains(frame) else { throw TrialFailure.bounds }
        }
        try await check(step, menu: menu) {
            guard let current = try? element.snapshot() else { return false }
            return query.count == 1 && current.isEnabled && current.frame == frame && element.isHittable
        }
        element.click()
        return element
    }

    private func clickRow(at step: CommandStep) async throws {
        try await check(step)
        guard let title = step.rowTitle, let receipt = rowReceipt else { throw TrialFailure.rowLabel }
        let types: [XCUIElement.ElementType] = [.tableRow, .outlineRow]
        let row = NSPredicate(format: "elementType IN %@", types.map(\.rawValue) as NSArray)
        let rows = window.descendants(matching: .any).matching(row)
        let bounds = window.frame
        let containers = rows.allElementsBoundByAccessibilityElement.filter { candidate in
            let frame = candidate.frame
            return bounds.contains(frame) && receipt.matchesRow(frame.offsetBy(dx: -bounds.minX, dy: -bounds.minY))
        }
        guard containers.count == 1, let container = containers.first else { throw TrialFailure.rowContainer }
        let rowFrame = container.frame
        let labels = container.staticTexts.matching(NSPredicate(format: "value == %@", title))
        guard present(labels) else { throw TrialFailure.rowLabel }
        if step == .trashOpened || step == .trashReopened {
            try await selectOnlyTrashItem(at: step, row: container, labels: labels, receipt: receipt)
            return
        }
        let visible = labels.allElementsBoundByAccessibilityElement.filter(\.isHittable)
        guard !visible.isEmpty else { throw TrialFailure.hidden }
        guard visible.count == 1, let element = visible.first else { throw TrialFailure.rowDuplicate }
        guard element.isEnabled else { throw TrialFailure.disabled }
        let frame = element.frame
        guard !frame.isEmpty, bounds.contains(frame), rowFrame.contains(frame) else { throw TrialFailure.rowBounds }
        try await check(step) {
            let current = labels.allElementsBoundByAccessibilityElement.filter(\.isHittable)
            return current.count == 1 && current.first?.frame == frame && element.isEnabled
                && self.window.frame == bounds && container.frame == rowFrame && element.isHittable && element.frame == frame
        }
        guard rowReceipt?.rowFrame == receipt.rowFrame else { throw TrialFailure.changed }
        element.click()
    }

    private func selectOnlyTrashItem(
        at step: CommandStep, row: XCUIElement, labels: XCUIElementQuery, receipt: CommandReceipt
    ) async throws {
        let bounds = window.frame
        let frame = row.frame
        let tables = window.descendants(matching: .any).matching(NSPredicate(
            format: "elementType IN %@", [XCUIElement.ElementType.table.rawValue, XCUIElement.ElementType.outline.rawValue] as NSArray
        ))
        let candidates = tables.allElementsBoundByAccessibilityElement.filter { $0.frame.contains(frame) }
        guard candidates.count == 1, let table = candidates.first, table.isEnabled, table.isHittable else {
            throw TrialFailure.table
        }
        let rowTypes: [XCUIElement.ElementType] = [.tableRow, .outlineRow]
        let rows = table.descendants(matching: .any).matching(
            NSPredicate(format: "elementType IN %@", rowTypes.map(\.rawValue) as NSArray)
        )
        let point = table.coordinate(withNormalizedOffset: .zero).withOffset(
            CGVector(dx: frame.midX - table.frame.minX, dy: frame.midY - table.frame.minY)
        )
        let center = CGPoint(x: frame.midX, y: frame.midY)
        guard frame.contains(center), point.screenPoint == center else { throw TrialFailure.hitPoint }
        try await check(step) {
            let titles = labels.allElementsBoundByAccessibilityElement.filter(\.isHittable)
            guard !titles.isEmpty, titles.allSatisfy({ $0.isEnabled && frame.contains($0.frame) }),
                  rows.count == 1, rows.element.frame == frame, row.frame == frame,
                  self.window.frame == bounds, table.isEnabled, table.isHittable, table.frame.contains(frame),
                  point.screenPoint == center else { return false }
            return tables.allElementsBoundByAccessibilityElement.filter { $0.frame.contains(frame) }.count == 1
        }
        guard rowReceipt?.rowFrame == receipt.rowFrame else { throw TrialFailure.changed }
        point.click()
    }

    private func choose(_ menu: String, _ item: String, at step: CommandStep) async throws {
        let bar = app.menuBars.menuBarItems.matching(text(menu))
        try await click(bar, at: step)
        try await click(bar.element.menuItems.matching(text(item)), at: step, menu: menu)
    }

    private func button(_ title: String, at step: CommandStep) async throws {
        guard present(app.sheets), app.sheets.count == 1 else {
            throw TrialFailure.control
        }
        try await click(app.sheets.buttons.matching(text(title)), at: step)
    }

    private func trashButton(confirm: Bool) async throws {
        let step: CommandStep = confirm ? .confirmedTarget : .trashConfirmation
        try await check(step)
        let kinds: [XCUIElement.ElementType] = [.sheet, .alert, .dialog]
        let panel = NSPredicate(format: "elementType IN %@", kinds.map(\.rawValue) as NSArray)
        let prompts = app.descendants(matching: .any).matching(panel).containing(
            .staticText, identifier: "Move \"w\" to Trash?"
        )
        let title = confirm ? "Move to Trash" : "Cancel"
        let buttons = prompts.buttons.matching(NSPredicate(format: "title == %@ OR label == %@", title, title))
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            let visible = buttons.allElementsBoundByAccessibilityElement.filter(\.isHittable)
            guard visible.count <= 1 else { throw TrialFailure.control }
            guard let choice = visible.first else {
                try await Task.sleep(for: .milliseconds(30))
                continue
            }
            let frame = choice.frame
            try await check(step) {
                !frame.isEmpty && self.window.frame.contains(frame) && choice.isEnabled
                    && buttons.allElementsBoundByAccessibilityElement.filter(\.isHittable).count == 1
                    && choice.frame == frame && choice.isHittable
            }
            choice.click()
            return
        }
        throw TrialFailure.timeout
    }

    private func mask(_ visible: Bool, at step: CommandStep) async throws {
        try await check(step)
        let title = visible ? "Hide Password" : "Reveal Password"
        let button = window.buttons.matching(text(title))
        let mask = window.descendants(matching: .any).matching(text("••••••••••••"))
        guard present(button), button.count == 1, button.element.isHittable,
              mask.count == (visible ? 0 : 1) else { throw TrialFailure.control }
    }

    private func nameFields(in sheet: XCUIElement) -> [XCUIElement] {
        let labels = ["Name", "Name:"] as NSArray
        let named = NSPredicate(format: "title IN %@ OR label IN %@ OR value IN %@", labels, labels, labels)
        let references = sheet.staticTexts.matching(named).allElementsBoundByAccessibilityElement
        let label = references.count == 1 ? references.first?.frame : nil
        return sheet.textFields.allElementsBoundByAccessibilityElement.filter { field in
            guard let snapshot = try? field.snapshot() else { return false }
            let names = [snapshot.title, snapshot.label, snapshot.identifier, snapshot.placeholderValue]
            if names.contains(where: { $0 == "Name" || $0 == "Name:" }) { return true }
            guard let label, !label.isEmpty, snapshot.frame.minX >= label.maxX else { return false }
            return label.minY <= snapshot.frame.midY && snapshot.frame.midY <= label.maxY
                && snapshot.frame.minY <= label.midY && label.midY <= snapshot.frame.maxY
        }
    }

    private func enterName() async throws {
        try await check(.folderLogin)
        let sheets = app.sheets
        guard present(sheets), sheets.count == 1 else { throw TrialFailure.sheet }
        let sheet = sheets.element
        let fields = nameFields(in: sheet)
        guard !fields.isEmpty else { throw TrialFailure.name }
        guard fields.count == 1, let field = fields.first else { throw TrialFailure.ambiguous }
        let frame = field.frame
        guard !frame.isEmpty, window.frame.contains(frame), sheet.frame.contains(frame) else {
            throw TrialFailure.bounds
        }
        guard field.isEnabled, field.isHittable else { throw TrialFailure.hidden }
        let current = {
            guard sheets.count == 1, sheet.exists, sheet.frame.contains(frame) else { return false }
            let matches = self.nameFields(in: sheet)
            return matches.count == 1 && matches.first?.frame == frame && field.frame == frame
                && field.isEnabled && field.isHittable
        }
        try await check(.folderLogin, controlIsCurrent: current)
        field.click()
        try await check(.nameFocused, controlIsCurrent: current)
        field.typeKey("w", modifierFlags: [])
    }

    func exercise() async throws {
        try await choose("Vault", "New Item", at: .ready)
        try await key(XCUIKeyboardKey.escape.rawValue, [], at: .contextualNote)
        try await key("n", [.command, .shift], at: .cancelled)
        try await key("x", [], at: .newFolder)
        try await button("Create", at: .folderNamed)
        try await key("n", .command, at: .folderCreated)
        try await enterName()
        try await key("s", .command, at: .draftNamed)
        try await choose("Vault", "Rename Folder…", at: .saved)
        try await key(XCUIKeyboardKey.rightArrow.rawValue, [], at: .renameFolder)
        try await key("a", .command, at: .renameFolder)
        try await key("y", [], at: .renameSelected)
        try await button("Rename", at: .renameTyped)
        try await choose("Item", "Duplicate", at: .renamed)
        try await button("Cancel", at: .duplicate)

        try await choose("Item", "Move to Trash…", at: .duplicateCancelled)
        try await trashButton(confirm: false)
        try await choose("Item", "Move to Trash…", at: .trashCancelled)
        try await trashButton(confirm: true)
        try await clickRow(at: .trashed)
        try await clickRow(at: .trashOpened)
        try await key("[", .command, at: .trashSelected)
        try await clickRow(at: .backToFolder)
        try await clickRow(at: .trashReopened)
        try await choose("Item", "Restore", at: .trashReselected)
        try await choose("View", "Hide Details", at: .restored)
        try await choose("Window", "Quick Access (⌥Space)", at: .detailsHidden)
        try await key("z", [], at: .quickSearch)
        try await key(XCUIKeyboardKey.return.rawValue, .shift, at: .quickResult)

        try await mask(false, at: .handoff)
        try await choose("Item", "Copy Password", at: .handoff)
        try await key("p", .command, at: .itemCopied)
        try await mask(true, at: .revealed)
        try await choose("Item", "Hide", at: .revealed)
        try await mask(false, at: .masked)
        try await key("p", [.command, .shift], at: .masked)
        try await key(XCUIKeyboardKey.rightArrow.rawValue, [], at: .passwordPage)
        try await key("c", .command, at: .usernamePage)
        try await key(XCUIKeyboardKey.escape.rawValue, [], at: .pageCopied)
        try await key("f", .command, at: .dismissed)
        try await key("z", [], at: .findFocused)
        try await key("a", .command, at: .filtered)
        try await key("p", .command, at: .selectAll)
        try await key(XCUIKeyboardKey.delete.rawValue, [], at: .textProtected)
        try await key("l", .command, at: .cleared)
        try await check(.locked)
        guard present(window.staticTexts.matching(text("Fixture locked"))) else {
            throw TrialFailure.control
        }
    }
}
