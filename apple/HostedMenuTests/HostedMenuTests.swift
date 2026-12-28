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
        let pasteboard = NSPasteboard(name: .init(rawValue: run.pasteboardName))
        defer { pasteboard.releaseGlobally() }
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
        try probe.measure(pasteboard)
    }
}

@MainActor
private struct MenuProbe {
    private enum InputError: Error {
        case focusLost
        case wrongWindow
        case unsafeTarget
        case missedClick
        case unexpectedMenu
    }

    let run: MenuRun
    let app: XCUIApplication
    let window: XCUIElement

    func measure(_ pasteboard: NSPasteboard) throws {
        let initialChangeCount = pasteboard.changeCount
        try run.report("RC_MENU receipt checking")
        let initial = try requireFocus().receipt
        try run.report("RC_MENU receipt received")
        XCTAssertEqual(initial.count, 0)
        XCTAssertEqual(initial.menuStarts, 0)
        XCTAssertEqual(initial.menuEnds, 0)
        try run.report("RC_MENU host focused")
        try run.report("RC_MENU username locating")
        let initialWindow = try snapshot(showing: "Username")
        let username = try textFrame("Username", in: initialWindow)
        try run.report("RC_MENU username located")
        var previous = try click("username", at: username.center, after: initial, expectedLargeType: false)
        for state in ["masked", "revealed"] {
            try run.report("RC_MENU \(state) locating")
            let expected = state == "masked" ? "••••••••••••" : MenuRun.password
            let current = try snapshot(showing: "Password", expected)
            let label = try textFrame("Password", in: current)
            let value = try textFrame(expected, in: current)
            XCTAssertLessThan(label.midY, value.minY)
            XCTAssertLessThan(abs(label.minX - value.minX), 12)
            let row = label.union(value)
            let (largeType, eye, copy) = try buttons(beside: row, in: current)
            XCTAssertTrue(current.frame.contains(largeType.frame))
            XCTAssertLessThan(largeType.frame.maxX, eye.frame.minX)
            XCTAssertLessThan(eye.frame.maxX, copy.frame.minX)
            XCTAssertGreaterThan(eye.frame.minX - row.maxX, 40)
            XCTAssertGreaterThan(largeType.frame.minX - row.maxX, 40)
            let gap = CGPoint(x: (row.maxX + largeType.frame.minX) / 2, y: row.midY)
            previous = try click("\(state)-label", at: label.center, after: previous, expectedLargeType: true)
            previous = try click("\(state)-value", at: value.center, after: previous, expectedLargeType: true)
            previous = try click("\(state)-gap", at: gap, after: previous, expectedLargeType: true)
            if state == "masked" {
                let activation = try press(largeType, after: previous)
                previous = try requireIdle(after: activation.before)
                let afterPress = try snapshot(showing: expected)
                XCTAssertEqual(try textFrame(expected, in: afterPress), value)
                XCTAssertEqual(pasteboard.changeCount, initialChangeCount)
                try run.report("RC_MENU masked mask-and-clipboard-unchanged")
                let confirmed = try focusedReceipt()
                guard activation.before.passwordPresentedAt == 0, confirmed.count == previous.count,
                      confirmed.menuStarts == previous.menuStarts, confirmed.menuEnds == previous.menuEnds,
                      confirmed.primaryCount == activation.before.primaryCount + 1,
                      confirmed.primaryAt >= activation.sentAt, activation.target.contains(confirmed.primaryPoint),
                      confirmed.passwordPresentedAt >= confirmed.primaryAt,
                      confirmed.passwordPresentedAt <= DispatchTime.now().uptimeNanoseconds else {
                    try run.report("RC_MENU host password-model-mismatch")
                    throw InputError.missedClick
                }
                try run.report("RC_MENU masked password-model-confirmed")
                previous = try press(eye, after: previous).before
                try run.report("RC_MENU reveal sent")
            } else {
                XCTAssertEqual(pasteboard.changeCount, initialChangeCount)
                try run.report("RC_MENU copy checking")
                _ = try press(copy, after: previous)
                try run.report("RC_MENU copy sent")
                _ = try requireFocus()
                XCTAssertGreaterThan(pasteboard.changeCount, initialChangeCount)
                XCTAssertTrue(pasteboard.string(forType: .string) == MenuRun.password)
                XCTAssertTrue(pasteboard.types?.contains(.init("org.nspasteboard.ConcealedType")) == true)
                try run.report("RC_MENU copy verified")
            }
        }
    }

    private func snapshot(showing texts: String...) throws -> any XCUIElementSnapshot {
        for text in texts {
            let match = NSPredicate(format: "value == %@ OR label == %@ OR title == %@", text, text, text)
            let element = window.descendants(matching: .any).matching(match).firstMatch
            if !element.exists {
                XCTAssertTrue(element.waitForExistence(timeout: 5))
            }
        }
        return try requireFocus().snapshot
    }

    private func textFrame(_ text: String, in snapshot: any XCUIElementSnapshot) throws -> CGRect {
        let element = descendants(.any, in: snapshot).first {
            $0.label == text || $0.title == text || ($0.value as? String) == text
        }
        let frame = try XCTUnwrap(element?.frame)
        XCTAssertTrue(snapshot.frame.contains(frame))
        XCTAssertGreaterThan(frame.width, 8)
        XCTAssertGreaterThan(frame.height, 8)
        return frame
    }

    @MainActor
    private struct RowButton {
        let element: XCUIElement
        let node: any XCUIElementSnapshot

        var frame: CGRect { node.frame }

        func matches(_ current: any XCUIElementSnapshot) -> Bool {
            current.elementType == .button && current.frame == frame && current.identifier == node.identifier
                && current.label == node.label && current.title == node.title
        }
    }

    private func buttons(
        beside row: CGRect, in snapshot: any XCUIElementSnapshot
    ) throws -> (RowButton, RowButton, RowButton) {
        let all = descendants(.button, in: snapshot)
        let nodes = all.filter {
            $0.frame.minX > row.maxX && abs($0.frame.midY - row.midY) < 8
        }.sorted { $0.frame.minX < $1.frame.minX }
        guard nodes.count == 3 else {
            try run.report("RC_MENU host unsafe-target")
            throw InputError.unsafeTarget
        }
        XCTAssertEqual(nodes.first?.label, "Show in Large Type")
        XCTAssertEqual(all.filter { $0.label == "Show in Large Type" }.count, 1)
        let labels = nodes.map { $0.label }
        let matches = NSPredicate(format: "label IN %@", labels as NSArray)
        let query = labels.contains("") ? window.buttons : window.buttons.matching(matches)
        let bound = try query.allElementsBoundByAccessibilityElement.map { element in
            (element: element, snapshot: try element.snapshot())
        }
        var buttons: [RowButton] = []
        for node in nodes {
            let candidates = bound.filter { $0.snapshot.frame == node.frame }
            XCTAssertEqual(candidates.count, 1)
            let candidate = try XCTUnwrap(candidates.first)
            let button = RowButton(element: candidate.element, node: node)
            XCTAssertTrue(button.matches(candidate.snapshot))
            XCTAssertTrue(node.isEnabled)
            XCTAssertTrue(candidate.snapshot.isEnabled)
            XCTAssertTrue(candidate.element.isHittable)
            buttons.append(button)
        }
        return (buttons[0], buttons[1], buttons[2])
    }

    private func press(
        _ button: RowButton, after previous: MenuReceipt
    ) throws -> (before: MenuReceipt, sentAt: UInt64, target: CGRect) {
        let current = try requireFocus().snapshot
        let live = try button.element.snapshot()
        guard button.matches(live), live.isEnabled, button.element.isHittable, current.frame.contains(button.frame) else {
            try run.report("RC_MENU host unsafe-target")
            throw InputError.unsafeTarget
        }
        let target = button.frame.offsetBy(dx: -current.frame.minX, dy: -current.frame.minY)
        let ready = try requireIdle(after: previous)
        let sentAt = DispatchTime.now().uptimeNanoseconds
        button.element.click()
        return (ready, sentAt, target)
    }

    private func requireFocus() throws -> (snapshot: any XCUIElementSnapshot, receipt: MenuReceipt) {
        guard let current = try? window.snapshot(), current.elementType == .window, current.title == run.title else {
            try run.report("RC_MENU window mismatch")
            throw InputError.wrongWindow
        }
        guard app.state == .runningForeground else {
            try run.report("RC_MENU host background")
            throw InputError.focusLost
        }
        return (current, try focusedReceipt())
    }

    private func focusedReceipt() throws -> MenuReceipt {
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

    private var hasHittableMenu: Bool {
        let menus = app.menus.allElementsBoundByAccessibilityElement
        if menus.contains(where: { $0.isHittable }) {
            return true
        }
        return app.menuItems.allElementsBoundByAccessibilityElement.contains { $0.isHittable }
    }

    private func requireIdle(after previous: MenuReceipt, escapeSentAt: UInt64? = nil) throws -> MenuReceipt {
        let deadline = ContinuousClock.now + .seconds(5)
        while true {
            let state = try focusedReceipt()
            guard state.count == previous.count, state.menuStarts == previous.menuStarts else {
                try run.report("RC_MENU host interaction-changed")
                throw InputError.unexpectedMenu
            }
            if state.menuEnds == previous.menuStarts && !hasHittableMenu {
                let verified = try requireFocus().receipt
                guard escapeSentAt == nil || ContinuousClock.now < deadline else {
                    try run.report("RC_MENU host dismissal-timeout")
                    throw InputError.unexpectedMenu
                }
                guard verified.count == previous.count, verified.menuStarts == previous.menuStarts,
                      verified.menuEnds == previous.menuStarts else {
                    try run.report("RC_MENU host interaction-changed")
                    throw InputError.unexpectedMenu
                }
                if let escapeSentAt, verified.endedAt < escapeSentAt {
                    try run.report("RC_MENU host tracking-ended")
                    throw InputError.unexpectedMenu
                }
                return verified
            }
            guard escapeSentAt != nil, ContinuousClock.now < deadline else {
                if state.menuEnds != previous.menuStarts {
                    try run.report("RC_MENU host tracking-active")
                } else {
                    try run.report("RC_MENU host popup-visible")
                }
                throw InputError.unexpectedMenu
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    private func isTracking(_ state: MenuReceipt, after previous: MenuReceipt) throws -> Bool {
        guard state.count == previous.count + 1 else {
            try run.report("RC_MENU host interaction-changed")
            throw InputError.unexpectedMenu
        }
        if state.menuStarts == previous.menuStarts && state.menuEnds == previous.menuEnds {
            return false
        }
        guard state.menuStarts == previous.menuStarts + 1, state.trackingClick == state.count else {
            try run.report("RC_MENU host interaction-changed")
            throw InputError.unexpectedMenu
        }
        guard state.menuEnds == previous.menuEnds else {
            try run.report("RC_MENU host tracking-ended")
            throw InputError.unexpectedMenu
        }
        return true
    }

    private func descendants(
        _ type: XCUIElement.ElementType, in node: any XCUIElementSnapshot
    ) -> [any XCUIElementSnapshot] {
        var matches: [any XCUIElementSnapshot] = []
        for child in node.children {
            if type == .any || child.elementType == type {
                matches.append(child)
            }
            matches.append(contentsOf: descendants(type, in: child))
        }
        return matches
    }

    private struct PopupObservation {
        var sawAnyMenu = false
        var sawMenu = false
        var sawItems = false
        var sawFrame = false

        var failure: String {
            if !sawMenu && sawAnyMenu { return "RC_MENU host popup-unmatched-identifier" }
            if !sawMenu { return "RC_MENU host popup-no-menu" }
            if !sawItems { return "RC_MENU host popup-no-descendants" }
            if !sawFrame { return "RC_MENU host popup-empty-frames" }
            return "RC_MENU host popup-no-hittable-items"
        }
    }

    private struct PopupTiming {
        enum Phase: String, CaseIterable {
            case native, exposed
        }

        enum Stage: String, CaseIterable {
            case wait, match, snapshot, menus, scan, identity, live, verify, confirm
        }

        var phase = Phase.native
        private var started = ContinuousClock.now
        private var elapsed: [Phase: [Stage: Duration]] = [:]

        mutating func finish(_ stage: Stage) {
            let now = ContinuousClock.now
            elapsed[phase, default: [:]][stage, default: .zero] += now - started
            started = now
        }

        private func bucket(_ duration: Duration?) -> String {
            guard let duration else { return "unused" }
            if duration < .milliseconds(100) { return "under100ms" }
            if duration < .milliseconds(250) { return "100-249ms" }
            if duration < .milliseconds(500) { return "250-499ms" }
            if duration < .milliseconds(750) { return "500-749ms" }
            if duration < .seconds(1) { return "750-999ms" }
            if duration < .milliseconds(1500) { return "1000-1499ms" }
            if duration < .seconds(2) { return "1500-1999ms" }
            return "2000ms-plus"
        }

        func report(to run: MenuRun, region: String) throws {
            for phase in Phase.allCases {
                guard let times = elapsed[phase] else { continue }
                let stages = Stage.allCases.map { stage in
                    "\(stage.rawValue)=\(bucket(times[stage]))"
                }
                try run.report("RC_MENU \(region) \(phase.rawValue) \(stages.joined(separator: " "))")
            }
        }
    }

    private struct PopupHit {
        let menu: XCUIElement
        let item: XCUIElement
        let frame: CGRect
        let itemCount: Int
    }

    private struct MenuLayout: Equatable {
        let identifier: String
        let itemFrames: [CGRect]
    }

    private func visibleLayout(of menu: any XCUIElementSnapshot) -> MenuLayout? {
        let frames = descendants(.menuItem, in: menu).map { $0.frame }
        guard frames.contains(where: { !$0.isEmpty }) else { return nil }
        return MenuLayout(identifier: menu.identifier, itemFrames: frames)
    }

    private func ownedHit(
        in element: XCUIElement, snapshot: any XCUIElementSnapshot, items: [XCUIElement]? = nil
    ) throws -> (item: XCUIElement, frame: CGRect)? {
        let nodes = snapshot.children
        let children: [XCUIElement]
        if let items, items.count == nodes.count, nodes.allSatisfy({ $0.elementType == .menuItem }) {
            children = items
        } else {
            children = element.children(matching: .any).allElementsBoundByAccessibilityElement
        }
        guard children.count == nodes.count else {
            try run.report("RC_MENU host snapshot-child-count-changed")
            throw InputError.unexpectedMenu
        }
        for (node, child) in zip(nodes, children) {
            if node.elementType == .menu { continue }
            let candidate = node.elementType == .menuItem && !node.frame.isEmpty
            let container = node.children.contains { $0.elementType != .menu } && visibleLayout(of: node) != nil
            guard candidate || container else { continue }
            guard child.elementType == node.elementType, child.identifier == node.identifier else {
                try run.report("RC_MENU host popup-identity-mismatch")
                throw InputError.unexpectedMenu
            }
            if candidate, child.isHittable {
                guard child.frame == node.frame else {
                    try run.report("RC_MENU host snapshot-item-frame-changed")
                    throw InputError.unexpectedMenu
                }
                return (child, node.frame)
            }
            if container, let hit = try ownedHit(in: child, snapshot: node) {
                return hit
            }
        }
        return nil
    }

    private func snapshotHit(
        observation: inout PopupObservation, timing: inout PopupTiming
    ) throws -> PopupHit? {
        let snapshots = descendants(.menu, in: try app.snapshot())
        timing.finish(.snapshot)
        observation.sawAnyMenu = observation.sawAnyMenu || !snapshots.isEmpty
        let menus = app.menus
        guard menus.allElementsBoundByAccessibilityElement.count == snapshots.count else {
            try run.report("RC_MENU host snapshot-menu-count-changed")
            throw InputError.unexpectedMenu
        }
        let populated = menus.containing(.menuItem, identifier: nil).allElementsBoundByAccessibilityElement
        timing.finish(.menus)
        var pending = snapshots.compactMap { visibleLayout(of: $0) }
        var popup: PopupHit?
        for menu in populated {
            let snapshot = try menu.snapshot()
            guard let layout = visibleLayout(of: snapshot) else { continue }
            guard let index = pending.firstIndex(of: layout) else {
                try run.report("RC_MENU host snapshot-subtree-changed")
                throw InputError.unexpectedMenu
            }
            pending.remove(at: index)
            let items = menu.menuItems.allElementsBoundByAccessibilityElement
            guard items.count == layout.itemFrames.count else {
                try run.report("RC_MENU host snapshot-item-count-changed")
                if items.count < layout.itemFrames.count {
                    try run.report("RC_MENU host fewer-live-items")
                } else {
                    try run.report("RC_MENU host more-live-items")
                }
                throw InputError.unexpectedMenu
            }
            guard let hit = try ownedHit(in: menu, snapshot: snapshot, items: items) else { continue }
            guard menu.identifier == layout.identifier else {
                try run.report("RC_MENU host popup-identity-mismatch")
                throw InputError.unexpectedMenu
            }
            guard popup == nil else {
                try run.report("RC_MENU host multiple-popups")
                throw InputError.unexpectedMenu
            }
            popup = PopupHit(menu: menu, item: hit.item, frame: hit.frame, itemCount: items.count)
        }
        guard pending.isEmpty else {
            try run.report("RC_MENU host snapshot-subtree-changed")
            throw InputError.unexpectedMenu
        }
        timing.finish(.scan)
        return popup
    }

    private func visiblePopup(
        identifier: String, observation: inout PopupObservation, timing: inout PopupTiming
    ) throws -> XCUIElement? {
        let matches = app.menus.matching(.menu, identifier: identifier).allElementsBoundByAccessibilityElement
        timing.finish(.match)
        guard matches.count <= 1 else {
            try run.report("RC_MENU host multiple-popups")
            throw InputError.unexpectedMenu
        }
        let hit = try snapshotHit(observation: &observation, timing: &timing)
        if let hit, matches.isEmpty || hit.menu.identifier != identifier {
            try run.report("RC_MENU host popup-identity-mismatch")
            throw InputError.unexpectedMenu
        }
        guard let menu = matches.first else { return nil }
        guard menu.identifier == identifier else {
            try run.report("RC_MENU host popup-identity-mismatch")
            throw InputError.unexpectedMenu
        }
        timing.finish(.identity)
        observation.sawMenu = true
        if let hit {
            guard hit.itemCount == menu.menuItems.count, try hit.item.snapshot().frame == hit.frame,
                  menu.identifier == identifier else {
                try run.report("RC_MENU host interaction-changed")
                throw InputError.unexpectedMenu
            }
            timing.finish(.verify)
            return menu
        }
        let items = menu.menuItems.allElementsBoundByAccessibilityElement
        guard items.count == menu.menuItems.count else {
            try run.report("RC_MENU host interaction-changed")
            throw InputError.unexpectedMenu
        }
        timing.finish(.live)
        guard !items.isEmpty else { return nil }
        observation.sawItems = true
        for item in items {
            let frame = item.frame
            guard !frame.isEmpty else { continue }
            observation.sawFrame = true
            guard item.isHittable else { continue }
            timing.finish(.live)
            let snapshot = try item.snapshot()
            guard snapshot.frame == frame, menu.identifier == identifier else {
                try run.report("RC_MENU host interaction-changed")
                throw InputError.unexpectedMenu
            }
            timing.finish(.verify)
            return menu
        }
        timing.finish(.live)
        return nil
    }

    private func hasCurrentMenu(_ state: MenuReceipt) -> Bool {
        let now = DispatchTime.now().uptimeNanoseconds
        return state.menuPopulated && state.menuSampledAt >= state.receivedAt
            && state.menuStableSince >= state.receivedAt && state.menuSampledAt > state.menuStableSince
            && state.menuSampledAt <= now && now - state.menuSampledAt < 2_000_000_000
    }

    private func popup(
        for region: String, after previous: MenuReceipt
    ) throws -> (menu: XCUIElement, stableSince: UInt64)? {
        let deadline = ContinuousClock.now + .seconds(2)
        var timing = PopupTiming()
        defer {
            XCTAssertNoThrow(try timing.report(to: run, region: region))
        }
        let startedAt = DispatchTime.now().uptimeNanoseconds
        let identifier = run.menuIdentifier(for: previous.count + 1)
        var observation = PopupObservation()
        var requestedExposure = false
        repeat {
            let state = try focusedReceipt()
            if try isTracking(state, after: previous), state.menuSampledAt >= startedAt,
               hasCurrentMenu(state), state.menuInWindow == requestedExposure {
                timing.finish(.wait)
                let menu = try visiblePopup(identifier: identifier, observation: &observation, timing: &timing)
                let confirmed = try focusedReceipt()
                guard try isTracking(confirmed, after: previous), hasCurrentMenu(confirmed),
                      confirmed.menuStableSince == state.menuStableSince,
                      confirmed.menuSampledAt >= state.menuSampledAt, confirmed.menuInWindow == requestedExposure else {
                    try run.report("RC_MENU host interaction-changed")
                    throw InputError.unexpectedMenu
                }
                timing.finish(.confirm)
                if let menu {
                    guard ContinuousClock.now < deadline else {
                        try run.report("RC_MENU host popup-late")
                        throw InputError.unexpectedMenu
                    }
                    if requestedExposure {
                        try run.report("RC_MENU host xcui-live-after-exposure")
                    } else {
                        try run.report("RC_MENU host xcui-live-native")
                    }
                    return (menu, confirmed.menuStableSince)
                }
                if !observation.sawMenu, !requestedExposure, ContinuousClock.now < deadline {
                    if observation.sawAnyMenu {
                        try run.report("RC_MENU host xcui-native-unmatched")
                    } else {
                        try run.report("RC_MENU host xcui-native-no-menus")
                    }
                    timing.phase = .exposed
                    try Data().write(to: run.exposureRequest(for: state.count), options: .withoutOverwriting)
                    requestedExposure = true
                    observation = PopupObservation()
                }
            }
            Thread.sleep(forTimeInterval: 0.05)
        } while ContinuousClock.now < deadline
        let state = try focusedReceipt()
        if try isTracking(state, after: previous) {
            timing.finish(.wait)
            if state.menuSampledAt == 0 {
                try run.report("RC_MENU host appkit-unsampled")
            } else if !state.menuPopulated {
                try run.report("RC_MENU host appkit-no-items")
            } else if state.menuSampledAt < startedAt || !hasCurrentMenu(state) {
                try run.report("RC_MENU host appkit-stale")
            } else if state.menuInWindow != requestedExposure {
                try run.report("RC_MENU host appkit-exposure-missing")
            } else {
                try run.report(observation.failure)
            }
            throw InputError.unexpectedMenu
        }
        guard state.completed == state.count, state.released == state.count else {
            try run.report("RC_MENU host delivery-missing")
            throw InputError.missedClick
        }
        return nil
    }

    private func click(
        _ region: String, at point: CGPoint, after previous: MenuReceipt, expectedLargeType: Bool
    ) throws -> MenuReceipt {
        try run.report("RC_MENU \(region) checking-target")
        let frame = try requireFocus().snapshot.frame
        guard frame.contains(point) else {
            try run.report("RC_MENU host unsafe-target")
            throw InputError.unsafeTarget
        }
        let offset = CGVector(dx: point.x - frame.minX, dy: point.y - frame.minY)
        let target = window.coordinate(withNormalizedOffset: .zero).withOffset(offset)
        try run.report("RC_MENU \(region) checking-menu")
        if region == "username" && app.menus.firstMatch.exists {
            try run.report("RC_MENU username menu-node-present")
        }
        let before = try requireIdle(after: previous)
        try run.report("RC_MENU \(region) sending")
        let ready = try focusedReceipt()
        guard ready.count == before.count, ready.menuStarts == before.menuStarts, ready.menuEnds == before.menuEnds else {
            try run.report("RC_MENU host interaction-changed")
            throw InputError.unexpectedMenu
        }
        let sentAt = DispatchTime.now().uptimeNanoseconds
        target.rightClick()
        let delivery = try requireFocus().receipt
        guard delivery.count == before.count + 1, delivery.receivedAt >= sentAt,
              delivery.kind == "right-click" || delivery.kind == "control-click" else {
            try run.report("RC_MENU host delivery-missing")
            throw InputError.missedClick
        }
        guard abs(delivery.point.x - offset.dx) <= 2, abs(delivery.point.y - offset.dy) <= 2 else {
            try run.report("RC_MENU host delivery-misplaced")
            throw InputError.missedClick
        }
        try run.report("RC_MENU \(region) \(delivery.kind)")

        let completed: MenuReceipt
        let outcome: String
        if let popup = try popup(for: region, after: before) {
            let menu = popup.menu
            let items = menu.menuItems
            XCTAssertGreaterThan(items.count, 0)
            let large = items["Show in Large Type"]
            if large.exists {
                XCTAssertTrue(large.isEnabled)
                XCTAssertTrue(large.isHittable)
                outcome = "large-type"
            } else if items["Copy"].exists || items["Select All"].exists || items["Speech"].exists {
                outcome = "text"
            } else {
                outcome = "other"
            }
            XCTAssertTrue(menu.exists)
            XCTAssertTrue(items.allElementsBoundByAccessibilityElement.contains { $0.isHittable })
            guard menu.identifier == run.menuIdentifier(for: delivery.count) else {
                try run.report("RC_MENU host popup-identity-mismatch")
                throw InputError.unexpectedMenu
            }
            let active = try requireFocus().receipt
            guard try isTracking(active, after: before), hasCurrentMenu(active),
                  active.menuStableSince == popup.stableSince else {
                try run.report("RC_MENU host interaction-changed")
                throw InputError.unexpectedMenu
            }
            try run.report("RC_MENU \(region) \(outcome) escape-sending")
            let readyForEscape = try focusedReceipt()
            guard try isTracking(readyForEscape, after: before), hasCurrentMenu(readyForEscape),
                  readyForEscape.menuStableSince == active.menuStableSince,
                  readyForEscape.menuSampledAt >= active.menuSampledAt,
                  readyForEscape.menuInWindow == active.menuInWindow else {
                try run.report("RC_MENU host interaction-changed")
                throw InputError.unexpectedMenu
            }
            let escapeSentAt = DispatchTime.now().uptimeNanoseconds
            app.typeKey(.escape, modifierFlags: [])
            completed = try requireIdle(after: active, escapeSentAt: escapeSentAt)
            try run.report("RC_MENU \(region) \(outcome) escape-dismissed")
        } else {
            completed = try requireIdle(after: delivery)
            XCTAssertEqual(completed.count, delivery.count)
            XCTAssertEqual(completed.completed, delivery.count)
            XCTAssertEqual(completed.released, delivery.count)
            XCTAssertEqual(completed.menuStarts, before.menuStarts)
            outcome = "none"
            try run.report("RC_MENU \(region) none dispatch-complete")
        }
        XCTAssertEqual(outcome == "large-type", expectedLargeType)
        return completed
    }
}

private extension CGRect {
    var center: CGPoint { CGPoint(x: midX, y: midY) }
}
