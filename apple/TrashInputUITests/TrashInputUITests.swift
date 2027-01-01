import AppKit
import XCTest

final class TrashInputUITests: XCTestCase {
    @MainActor
    func testStopDuringSecondRead() async throws {
        continueAfterFailure = false
        let env = ProcessInfo.processInfo.environment
        let executable = try XCTUnwrap(Bundle.main.executableURL)
        let run = try XCTUnwrap(TrashRun(env, role: .runner, executable: executable))
        try checkGuards(run, executable: executable)
        let app = XCUIApplication(url: run.host)
        guard app.state == .notRunning, run.hosts.isEmpty else { throw InputFailure.identity }
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launchEnvironment = run.environment
        app.launchEnvironment["RC_TRASH_CALLER"] = String(ProcessInfo.processInfo.processIdentifier)
        addTeardownBlock {
            let finished = await MainActor.run {
                if let host = run.hosts.first, run.owns(host) { app.terminate() }
                return app.wait(for: .notRunning, timeout: 6) && run.hosts.isEmpty
            }
            XCTAssertTrue(finished)
            if finished { try run.mark("terminated") }
        }
        app.launch()
        do {
            try await TrashTrial(app: app, run: run).exercise()
        } catch let failure as InputFailure {
            try run.write(failure.rawValue, to: "failure")
            throw failure
        }
    }

    @MainActor
    private func checkGuards(_ run: TrashRun, executable: URL) throws {
        for key in run.environment.keys {
            var missing = run.environment
            missing.removeValue(forKey: key)
            XCTAssertNil(TrashRun(missing, role: .runner, executable: executable))
        }
        for (key, replacement) in [
            ("GITHUB_EVENT_NAME", "push"), ("GITHUB_HEAD_REF", "751-mac-command-walkthrough"),
            ("GITHUB_BASE_REF", "other"), ("RUNNER_ENVIRONMENT", "self-hosted"),
            ("GITHUB_RUN_ID", "9" + (run.environment["GITHUB_RUN_ID"] ?? "")),
            ("GITHUB_RUN_ATTEMPT", "9" + (run.environment["GITHUB_RUN_ATTEMPT"] ?? "")),
            ("RC_TRASH_INPUT", "local"), ("RC_TRASH_ROOT", run.root.appending(path: "other").path),
            ("RC_TRASH_TREE", String(repeating: "0", count: 40)),
        ] {
            var wrong = run.environment
            wrong[key] = replacement
            XCTAssertNil(TrashRun(wrong, role: .runner, executable: executable))
        }
        XCTAssertNil(TrashRun(run.environment, role: .host, executable: executable))
        XCTAssertNil(TrashRun(run.environment, role: .runner, executable: executable.appendingPathExtension("other")))
        let request = TrashRequest(id: UUID(), stage: .allPrompt)
        let reply = TrashReceipt(request: request, pid: 1, main: 2, key: 3, time: 10)
        XCTAssertTrue(reply.matches(request, pid: 1, main: 2, sheet: 3, now: 11))
        XCTAssertFalse(reply.matches(request, pid: 5, main: 2, sheet: 3, now: 11))
        XCTAssertFalse(reply.matches(request, pid: 1, main: 5, sheet: 3, now: 11))
        XCTAssertFalse(reply.matches(request, pid: 1, main: 2, sheet: 5, now: 11))
        XCTAssertFalse(reply.matches(request, pid: 1, main: 2, sheet: 3, now: 500_000_010))
        let other = TrashRequest(id: UUID(), stage: .allPrompt)
        XCTAssertFalse(reply.matches(other, pid: 1, main: 2, sheet: 3, now: 11))
        let unfocused = TrashReceipt(request: request, pid: 1, main: 2, key: 2, time: 10)
        XCTAssertFalse(unfocused.matches(request, pid: 1, main: 2, sheet: nil, now: 11))
        var target = reply
        let row = CGRect(x: 40, y: 60, width: 240, height: 42)
        XCTAssertFalse(target.matchesRow(row))
        target.selectedRow = row
        XCTAssertTrue(target.matchesRow(row))
        XCTAssertFalse(target.matchesRow(row.offsetBy(dx: 0, dy: row.height)))
        XCTAssertFalse(target.matchesRow(row.offsetBy(dx: -row.width, dy: 0)))
        let sidebar = TrashRequest(id: UUID(), stage: .vaultCancelled)
        let list = TrashRequest(id: sidebar.id, stage: .filtered)
        let response = TrashReceipt(request: sidebar, pid: 1, main: 2, key: 2, time: 10, selectedRow: row)
        XCTAssertTrue(response.matches(sidebar, pid: 1, main: 2, sheet: nil, now: 11))
        XCTAssertFalse(response.matches(list, pid: 1, main: 2, sheet: nil, now: 11))
        let bounds = CGRect(x: 120, y: 90, width: 900, height: 600)
        let screenRow = row.offsetBy(dx: bounds.minX, dy: bounds.minY)
        let center = CGPoint(x: screenRow.midX, y: screenRow.midY)
        XCTAssertEqual(response.rowCenter(in: bounds, matching: [screenRow]), center)
        XCTAssertNil(response.rowCenter(in: bounds, matching: [screenRow, screenRow]))
        XCTAssertNil(response.rowCenter(in: bounds, matching: []))
        XCTAssertNil(response.rowCenter(in: bounds, matching: [screenRow, screenRow.offsetBy(dx: 0, dy: 1)]))
        XCTAssertNil(response.rowCenter(in: bounds, matching: [screenRow.offsetBy(dx: 0, dy: row.height)]))
        XCTAssertNil(response.rowCenter(in: bounds.offsetBy(dx: bounds.width, dy: 0), matching: [screenRow]))
        try run.mark("guarded")
    }
}

private enum InputFailure: String, Error {
    case identity, focus, timeout, progress, outcome
    case ambiguous, missing, hidden, disabled, bounds, changed
    case rowMissing, rowAmbiguous, rowChanged, rowLabel, rowDisabled, rowBounds
    case tableMissing, tableAmbiguous, tableDisabled, tableHidden, tableChanged, hitPoint
}

@MainActor
private final class TrashTrial {
    private let app: XCUIApplication
    private let run: TrashRun
    private let host: NSRunningApplication
    private let window: XCUIElement
    private var main: Int?
    private var sheet: Int?
    private var rowReceipt: TrashReceipt?

    init(app: XCUIApplication, run: TrashRun) throws {
        self.app = app
        self.run = run
        guard let host = run.hosts.first, run.owns(host) else { throw InputFailure.identity }
        self.host = host
        window = app.windows[run.title]
        guard window.waitForExistence(timeout: 10) else { throw InputFailure.focus }
    }

    private func require(_ stage: TrashStage, current: (() throws -> Bool)? = nil) async throws {
        guard let snapshot = try? window.snapshot(), snapshot.title == run.title,
              app.windows.matching(NSPredicate(format: "title == %@", run.title)).count == 1 else {
            throw InputFailure.focus
        }
        let deadline = ContinuousClock.now + .seconds(8)
        guard app.state == .runningForeground else { throw InputFailure.focus }
        try await confirmFocus(stage, deadline: deadline)
        if let current {
            guard app.state == .runningForeground else { throw InputFailure.focus }
            guard try current() else { throw InputFailure.changed }
            let validUntil = ContinuousClock.now + .milliseconds(500)
            try await confirmFocus(stage, deadline: min(validUntil, deadline))
        }
    }

    private func confirmFocus(_ stage: TrashStage, deadline: ContinuousClock.Instant) async throws {
        let request = TrashRequest(id: UUID(), stage: stage)
        try run.write(request, to: "request")
        while ContinuousClock.now < deadline {
            if let receipt: TrashReceipt = run.read("receipt"), receipt.request == request {
                guard host.isActive, run.activeHost(host),
                      receipt.matches(request, pid: host.processIdentifier, main: main, sheet: sheet),
                      ContinuousClock.now < deadline else {
                    throw InputFailure.focus
                }
                if stage.rowTitle != nil { rowReceipt = receipt }
                main = receipt.main
                sheet = stage.sheet ? receipt.key : nil
                return
            }
            try await Task.sleep(for: .milliseconds(30))
        }
        throw InputFailure.timeout
    }

    private func named(_ text: String) -> NSPredicate {
        NSPredicate(format: "title == %@ OR label == %@ OR value == %@", text, text, text)
    }

    private func control(_ query: XCUIElementQuery, at stage: TrashStage) async throws -> XCUIElement {
        try await require(stage)
        let deadline = ContinuousClock.now + .seconds(5)
        var reason = InputFailure.missing
        while ContinuousClock.now < deadline {
            let matches = query.allElementsBoundByAccessibilityElement
            let visible = matches.filter(\.isHittable)
            guard visible.count <= 1 else { throw InputFailure.ambiguous }
            if let choice = visible.first, choice.isEnabled {
                let frame = choice.frame
                let menuItem = stage.menu && choice.elementType == .menuItem
                let barItem = (stage == .cancelled || stage == .itemCancelled) && choice.elementType == .menuBarItem
                guard !frame.isEmpty, menuItem || barItem || window.frame.contains(frame) else {
                    throw InputFailure.bounds
                }
                try await require(stage) {
                    query.allElementsBoundByAccessibilityElement.filter(\.isHittable).count == 1
                        && choice.isEnabled && choice.isHittable && choice.frame == frame
                }
                return choice
            }
            reason = matches.isEmpty ? .missing : .hidden
            if !visible.isEmpty { reason = .disabled }
            try await Task.sleep(for: .milliseconds(40))
        }
        throw reason
    }

    private func prompt(_ title: String, button: String) -> XCUIElementQuery {
        let types: [XCUIElement.ElementType] = [.sheet, .alert, .dialog]
        let panel = NSPredicate(format: "elementType IN %@", types.map(\.rawValue) as NSArray)
        let prompts = app.descendants(matching: .any).matching(panel).containing(.staticText, identifier: title)
        return prompts.buttons.matching(named(button))
    }

    private func verifyProgress() throws {
        let query = window.progressIndicators.matching(identifier: "TrashDeletionProgress")
        guard query.firstMatch.waitForExistence(timeout: 5), query.count == 1 else { throw InputFailure.progress }
        let indicator = query.element
        let count = "1 of 3 processed"
        guard !indicator.frame.isEmpty, window.frame.contains(indicator.frame),
              window.staticTexts.matching(named(count)).count == 1 else { throw InputFailure.progress }
        if let value = indicator.value as? NSNumber {
            guard abs(value.doubleValue - 1.0 / 3.0) < 0.001 else { throw InputFailure.progress }
        } else if indicator.value as? String != count {
            throw InputFailure.progress
        }
        try run.mark("measured")
    }

    private func openRowMenu(at stage: TrashStage) async throws {
        try await require(stage)
        guard let title = stage.rowTitle, let receipt = rowReceipt, receipt.request.stage == stage else {
            throw InputFailure.focus
        }
        let bounds = window.frame
        let types: [XCUIElement.ElementType] = [.tableRow, .outlineRow]
        let rows = window.descendants(matching: .any).matching(
            NSPredicate(format: "elementType IN %@", types.map(\.rawValue) as NSArray)
        )
        func matchingRows() -> [XCUIElement] {
            rows.allElementsBoundByAccessibilityElement.filter {
                receipt.matchesRow($0.frame.offsetBy(dx: -bounds.minX, dy: -bounds.minY))
            }
        }
        let matches = matchingRows()
        guard let row = matches.first else { throw InputFailure.rowMissing }
        guard matches.count == 1 else { throw InputFailure.rowAmbiguous }
        let frame = row.frame
        guard let center = receipt.rowCenter(in: bounds, matching: matches.map(\.frame)) else {
            throw InputFailure.rowBounds
        }
        let labels = row.staticTexts.matching(NSPredicate(format: "value == %@", title))
        let tableTypes: [XCUIElement.ElementType] = [.table, .outline]
        let tables = window.descendants(matching: .any).matching(
            NSPredicate(format: "elementType IN %@", tableTypes.map(\.rawValue) as NSArray)
        )
        func matchingTable() throws -> XCUIElement {
            let candidates = tables.allElementsBoundByAccessibilityElement.filter { $0.frame.contains(frame) }
            guard let table = candidates.first else { throw InputFailure.tableMissing }
            guard candidates.count == 1 else { throw InputFailure.tableAmbiguous }
            guard table.isEnabled else { throw InputFailure.tableDisabled }
            guard table.isHittable else { throw InputFailure.tableHidden }
            return table
        }
        let table = try matchingTable()
        let tableFrame = table.frame
        let point = table.coordinate(withNormalizedOffset: .zero).withOffset(
            CGVector(dx: center.x - tableFrame.minX, dy: center.y - tableFrame.minY)
        )
        try await require(stage) {
            let current = matchingRows()
            guard current.count == 1, current.first?.frame == frame, row.frame == frame, self.window.frame == bounds,
                  receipt.rowCenter(in: bounds, matching: current.map(\.frame)) == center else {
                throw InputFailure.rowChanged
            }
            let titles = labels.allElementsBoundByAccessibilityElement.filter(\.isHittable)
            guard !titles.isEmpty else { throw InputFailure.rowLabel }
            guard titles.allSatisfy(\.isEnabled) else { throw InputFailure.rowDisabled }
            guard titles.allSatisfy({ !$0.frame.isEmpty && frame.contains($0.frame) }) else {
                throw InputFailure.rowBounds
            }
            guard try matchingTable().frame == tableFrame, table.frame == tableFrame,
                  table.isEnabled, table.isHittable else { throw InputFailure.tableChanged }
            guard point.screenPoint == center else { throw InputFailure.hitPoint }
            return true
        }
        guard rowReceipt?.request.stage == stage, rowReceipt?.selectedRow == receipt.selectedRow else {
            throw InputFailure.rowChanged
        }
        point.rightClick()
    }

    private func choose(_ menu: String, _ title: String, from stage: TrashStage, opening: TrashStage) async throws {
        let bar = app.menuBars.menuBarItems.matching(named(menu))
        let parent = try await control(bar, at: stage)
        parent.click()
        let item = try await control(parent.menuItems.matching(named(title)), at: opening)
        item.click()
    }

    private func cancel(_ title: String, at stage: TrashStage) async throws {
        let button = try await control(prompt(title, button: "Cancel"), at: stage)
        button.click()
    }

    func exercise() async throws {
        try await openRowMenu(at: .filtered)
        let command = app.descendants(matching: .menuItem).matching(named("Delete Permanently…"))
        let remove = try await control(command, at: .context)
        remove.click()

        let selection = prompt("Permanently delete 2 selected items?", button: "Cancel")
        _ = try await control(selection, at: .selectionPrompt)
        app.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])

        try await choose("Item", "Delete Permanently…", from: .cancelled, opening: .itemMenu)
        try await cancel("Permanently delete 2 selected items?", at: .itemPrompt)
        try await choose("Vault", "Empty Trash…", from: .itemCancelled, opening: .vaultMenu)
        let allTitle = "Permanently delete all 3 items in Trash?"
        try await cancel(allTitle, at: .vaultPrompt)
        try await openRowMenu(at: .vaultCancelled)
        let sidebarEmpty = app.descendants(matching: .menuItem).matching(named("Empty Trash…"))
        let sidebarCommand = try await control(sidebarEmpty, at: .sidebarMenu)
        sidebarCommand.click()
        try await cancel(allTitle, at: .sidebarPrompt)

        let empty = try await control(window.buttons.matching(named("Empty Trash…")), at: .sidebarCancelled)
        empty.click()
        let all = prompt("Permanently delete all 3 items in Trash?", button: "Empty Trash")
        let confirm = try await control(all, at: .allPrompt)
        confirm.click()

        try await require(.progress)
        try verifyProgress()
        let stop = try await control(window.buttons.matching(identifier: "StopTrashDeletion"), at: .progress)
        stop.click()
        try await require(.stopping)
        try await require(.finished)
        let report = window.staticTexts.matching(named("1 deleted, 2 unprocessed."))
        guard report.firstMatch.waitForExistence(timeout: 5), report.count == 1,
              window.frame.contains(report.element.frame), !report.element.frame.isEmpty,
              !window.buttons["StopTrashDeletion"].exists else { throw InputFailure.outcome }
        let dismiss = try await control(window.buttons.matching(named("Dismiss")), at: .finished)
        dismiss.click()
        try await require(.dismissed)
        guard !report.firstMatch.exists else { throw InputFailure.outcome }
    }
}
