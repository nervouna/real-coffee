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
        try run.mark("guarded")
    }
}

private enum InputFailure: String, Error {
    case identity, focus, control, timeout, progress, outcome
}

@MainActor
private final class TrashTrial {
    private let app: XCUIApplication
    private let run: TrashRun
    private let host: NSRunningApplication
    private let window: XCUIElement
    private var main: Int?
    private var sheet: Int?

    init(app: XCUIApplication, run: TrashRun) throws {
        self.app = app
        self.run = run
        guard let host = run.hosts.first, run.owns(host) else { throw InputFailure.identity }
        self.host = host
        window = app.windows[run.title]
        guard window.waitForExistence(timeout: 10) else { throw InputFailure.focus }
    }

    private func require(_ stage: TrashStage, current: (() -> Bool)? = nil) async throws {
        guard window.exists, window.title == run.title,
              app.windows.matching(NSPredicate(format: "title == %@", run.title)).count == 1 else {
            throw InputFailure.focus
        }
        let deadline = ContinuousClock.now + .seconds(8)
        guard app.state == .runningForeground else { throw InputFailure.focus }
        try await confirmFocus(stage, deadline: deadline)
        if let current {
            guard app.state == .runningForeground else { throw InputFailure.focus }
            guard current() else { throw InputFailure.control }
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
        while ContinuousClock.now < deadline {
            let visible = query.allElementsBoundByAccessibilityElement.filter(\.isHittable)
            guard visible.count <= 1 else { throw InputFailure.control }
            if let choice = visible.first, choice.isEnabled {
                let frame = choice.frame
                guard !frame.isEmpty, stage == .context || window.frame.contains(frame) else {
                    throw InputFailure.control
                }
                try await require(stage) {
                    query.allElementsBoundByAccessibilityElement.filter(\.isHittable).count == 1
                        && choice.isEnabled && choice.isHittable && choice.frame == frame
                }
                return choice
            }
            try await Task.sleep(for: .milliseconds(40))
        }
        throw InputFailure.control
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

    func exercise() async throws {
        let row = window.staticTexts.matching(named("Visible b"))
        let selected = try await control(row, at: .filtered)
        selected.rightClick()
        let command = app.descendants(matching: .menuItem).matching(named("Delete Permanently…"))
        let remove = try await control(command, at: .context)
        remove.click()

        let selection = prompt("Permanently delete 2 selected items?", button: "Cancel")
        _ = try await control(selection, at: .selectionPrompt)
        app.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])

        let empty = try await control(window.buttons.matching(named("Empty Trash…")), at: .cancelled)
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
