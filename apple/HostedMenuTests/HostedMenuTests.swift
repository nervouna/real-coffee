import AppKit
import XCTest

final class HostedMenuTests: XCTestCase {
    @MainActor
    func testSecondaryInput() throws {
        continueAfterFailure = false
        let environment = ProcessInfo.processInfo.environment
        let executable = try XCTUnwrap(Bundle.main.executableURL)
        let run = try XCTUnwrap(MenuRun(environment: environment, executable: executable))
        for key in Array(MenuRun.requirements.keys) + ["RUNNER_TEMP", "RC_MENU_DIRECTORY"] {
            var missing = environment
            missing.removeValue(forKey: key)
            XCTAssertNil(MenuRun(environment: missing, executable: executable))
        }
        var local = environment
        local["RUNNER_ENVIRONMENT"] = "self-hosted"
        XCTAssertNil(MenuRun(environment: local, executable: executable))
        XCTAssertNil(MenuRun(environment: environment, executable: URL(filePath: "/Applications/Local")))
        try run.report("RC_MENU prerequisites refused-unsafe-input")

        let app = XCUIApplication()
        app.launchEnvironment = environment.filter { key, _ in
            MenuRun.requirements[key] != nil || key == "RUNNER_TEMP" || key == "RC_MENU_DIRECTORY"
        }
        let forwarded = try XCTUnwrap(MenuRun(environment: app.launchEnvironment, executable: executable))
        XCTAssertEqual(forwarded.root, run.root)
        addTeardownBlock {
            let terminated = await MainActor.run {
                app.terminate()
                return app.wait(for: .notRunning, timeout: 5)
            }
            XCTAssertTrue(terminated)
            if terminated {
                try run.report("RC_MENU host terminated")
            }
        }
        try run.report("RC_MENU host launching")
        app.launch()
        try run.report("RC_MENU host launched")
        let window = app.windows[run.title]
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        try run.report("RC_MENU window located")
        let probe = MenuProbe(run: run, app: app, window: window)
        try probe.measure()
    }
}

@MainActor
private struct MenuProbe {
    private enum InputError: Error {
        case focusLost
        case wrongWindow
    }

    let run: MenuRun
    let app: XCUIApplication
    let window: XCUIElement

    private var menu: XCUIElement { app.menus.firstMatch }

    func measure() throws {
        try run.report("RC_MENU receipt checking")
        let initial = try requireFocus()
        try run.report("RC_MENU receipt received")
        XCTAssertEqual(initial.count, 0)
        XCTAssertEqual(initial.menuStarts, 0)
        try run.report("RC_MENU host focused")
        try run.report("RC_MENU username locating")
        let username = try textFrame("Username")
        try run.report("RC_MENU username located")
        try click("username", at: username.center, expectedLargeType: false)
        for state in ["masked", "revealed"] {
            try run.report("RC_MENU \(state) locating")
            let label = try textFrame("Password")
            let value = try textFrame(state == "masked" ? "••••••••••••" : MenuRun.password)
            XCTAssertLessThan(label.midY, value.minY)
            XCTAssertLessThan(abs(label.minX - value.minX), 12)
            let row = label.union(value)
            let buttons = window.buttons.allElementsBoundByIndex.filter {
                let frame = $0.frame
                return frame.minX > row.maxX && abs(frame.midY - row.midY) < 8
            }.sorted { $0.frame.minX < $1.frame.minX }
            XCTAssertEqual(buttons.count, 2)
            let eye = try XCTUnwrap(buttons.first)
            let copy = try XCTUnwrap(buttons.last)
            XCTAssertLessThan(eye.frame.maxX, copy.frame.minX)
            XCTAssertTrue(eye.isHittable)
            XCTAssertGreaterThan(eye.frame.minX - row.maxX, 40)
            let gap = CGPoint(x: (row.maxX + eye.frame.minX) / 2, y: row.midY)
            try click("\(state)-label", at: label.center, expectedLargeType: true)
            try click("\(state)-value", at: value.center)
            try click("\(state)-gap", at: gap)
            if state == "masked" {
                try requireFocus()
                XCTAssertFalse(menu.exists)
                eye.click()
            }
        }
    }

    private func textFrame(_ text: String) throws -> CGRect {
        let match = NSPredicate(format: "value == %@ OR label == %@ OR title == %@", text, text, text)
        let element = window.descendants(matching: .any).matching(match).firstMatch
        XCTAssertTrue(element.waitForExistence(timeout: 5))
        let frame = element.frame
        XCTAssertTrue(window.frame.contains(frame))
        XCTAssertGreaterThan(frame.width, 8)
        XCTAssertGreaterThan(frame.height, 8)
        return frame
    }

    @discardableResult
    private func requireFocus() throws -> MenuReceipt {
        guard window.exists, window.title == run.title else {
            try run.report("RC_MENU window mismatch")
            throw InputError.wrongWindow
        }
        guard app.state == .runningForeground else {
            try run.report("RC_MENU host background")
            throw InputError.focusLost
        }
        let receipt: MenuReceipt
        do {
            receipt = try run.receipt()
        } catch {
            try run.report("RC_MENU receipt unavailable")
            throw error
        }
        guard receipt.focused else {
            try run.report("RC_MENU host focus-lost")
            throw InputError.focusLost
        }
        return receipt
    }

    private func click(_ region: String, at point: CGPoint, expectedLargeType: Bool? = nil) throws {
        let before = try requireFocus()
        let frame = window.frame
        XCTAssertTrue(frame.contains(point))
        let offset = CGVector(dx: point.x - frame.minX, dy: point.y - frame.minY)
        let target = window.coordinate(withNormalizedOffset: .zero).withOffset(offset)
        XCTAssertFalse(menu.exists)
        try requireFocus()
        try run.report("RC_MENU \(region) sending")
        target.rightClick()
        let delivery = try requireFocus()
        XCTAssertEqual(delivery.count, before.count + 1)
        XCTAssertTrue(delivery.kind == "right-click" || delivery.kind == "control-click")
        XCTAssertEqual(delivery.point.x, offset.dx, accuracy: 2)
        XCTAssertEqual(delivery.point.y, offset.dy, accuracy: 2)
        try run.report("RC_MENU \(region) \(delivery.kind)")

        let outcome: String
        if menu.waitForExistence(timeout: 2) {
            let items = menu.menuItems
            XCTAssertGreaterThan(items.count, 0)
            let large = items["Show in Large Type"]
            if large.exists {
                XCTAssertTrue(large.isEnabled)
                outcome = "large-type"
            } else if items["Copy"].exists || items["Select All"].exists || items["Speech"].exists {
                outcome = "text"
            } else {
                outcome = "other"
            }
            try requireFocus()
            XCTAssertTrue(menu.exists)
            try run.report("RC_MENU \(region) \(outcome) escape-sending")
            app.typeKey(.escape, modifierFlags: [])
            XCTAssertTrue(menu.waitForNonExistence(timeout: 5))
            try requireFocus()
            try run.report("RC_MENU \(region) \(outcome) escape-dismissed")
        } else {
            let completed = try requireFocus()
            XCTAssertEqual(completed.completed, delivery.count)
            XCTAssertEqual(completed.released, delivery.count)
            XCTAssertEqual(completed.menuStarts, before.menuStarts)
            XCTAssertFalse(app.menuItems.firstMatch.exists)
            try requireFocus()
            outcome = "none"
            try run.report("RC_MENU \(region) none dispatch-complete")
        }
        if let expectedLargeType {
            XCTAssertEqual(outcome == "large-type", expectedLargeType)
        }
    }
}

private extension CGRect {
    var center: CGPoint { CGPoint(x: midX, y: midY) }
}
