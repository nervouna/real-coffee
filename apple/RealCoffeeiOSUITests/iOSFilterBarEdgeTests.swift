import XCTest

final class iOSFilterBarEdgeTests: XCTestCase {
    private var app: XCUIApplication!

    private func launchFixture(observeMotion: Bool = false) {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-rcUITestFixture"]
        #if DEBUG
        if observeMotion {
            app.launchArguments.append("-rcObserveFilterMotion")
        }
        #endif
        app.launch()
    }

    private func attachScreenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)

        let review = XCTAttachment(data: filterBar().screenshot().pngRepresentation, uniformTypeIdentifier: "public.png")
        review.name = "review-\(name)"
        review.lifetime = .keepAlways
        add(review)
    }

    private func filterBar() -> XCUIElement {
        let bar = app.scrollViews["categoryFilterBar"]
        XCTAssertTrue(bar.waitForExistence(timeout: 20))
        return bar
    }

    @MainActor
    private func descendants(
        _ type: XCUIElement.ElementType,
        in root: any XCUIElementSnapshot
    ) -> [any XCUIElementSnapshot] {
        var matches = [any XCUIElementSnapshot]()
        var pending = Array(root.children.reversed())
        while let element = pending.popLast() {
            if element.elementType == type {
                matches.append(element)
            }
            pending.append(contentsOf: element.children.reversed())
        }
        return matches
    }

    @MainActor
    private func dragFromChipGap(in bar: any XCUIElementSnapshot, appFrame: CGRect) throws {
        let buttons = descendants(.button, in: bar)
        var logins = [Int]()
        var notes = [Int]()
        for (index, button) in buttons.enumerated() {
            let label = button.label
            if label.hasPrefix("Logins") {
                logins.append(index)
            } else if label.hasPrefix("Notes") {
                notes.append(index)
            }
        }
        XCTAssertEqual(logins.count, 1)
        XCTAssertEqual(notes.count, 1)
        let left = try XCTUnwrap(logins.first)
        let right = try XCTUnwrap(notes.first)
        XCTAssertEqual(right, left + 1)

        let bounds = bar.frame
        for frame in [appFrame, bounds, buttons[left].frame, buttons[right].frame] {
            XCTAssertFalse(frame.isInfinite)
            XCTAssertTrue(frame.minX.isFinite && frame.maxX.isFinite)
            XCTAssertTrue(frame.minY.isFinite && frame.maxY.isFinite)
            XCTAssertTrue(frame.size.width > 0 && frame.size.height > 0)
        }
        XCTAssertFalse(bounds.isEmpty)
        XCTAssertTrue(appFrame.contains(bounds))
        let loginFrame = buttons[left].frame.intersection(bounds)
        let noteFrame = buttons[right].frame.intersection(bounds)
        for frame in [loginFrame, noteFrame] {
            XCTAssertFalse(frame.isEmpty)
            XCTAssertLessThan(frame.minY, bounds.midY)
            XCTAssertGreaterThan(frame.maxY, bounds.midY)
        }
        XCTAssertLessThan(loginFrame.maxX, noteFrame.minX)
        let gapMidX = (loginFrame.maxX + noteFrame.minX) / 2
        let start = (gapMidX - bounds.minX) / bounds.width
        XCTAssertGreaterThan(start, 0.5)
        XCTAssertLessThan(start, 1)

        let identifier = NSPredicate(format: "identifier == %@", bar.identifier)
        let scrollers = app.scrollViews.matching(identifier).allElementsBoundByAccessibilityElement
        XCTAssertEqual(scrollers.count, 1)
        let scroller = try XCTUnwrap(scrollers.first)
        XCTAssertTrue(scroller.isHittable)
        XCTAssertTrue(scroller.isEnabled)
        XCTAssertTrue(scroller.frame == bounds)

        let dragStart = scroller.coordinate(withNormalizedOffset: CGVector(dx: start, dy: 0.5))
        let dragEnd = dragStart.withOffset(CGVector(dx: -bounds.width / 2, dy: 0))
        let startPoint = dragStart.screenPoint
        let endPoint = dragEnd.screenPoint
        for point in [startPoint, endPoint] {
            XCTAssertTrue(point.x.isFinite && point.y.isFinite)
            XCTAssertTrue(bounds.contains(point) && point.y == bounds.midY)
        }
        XCTAssertTrue(startPoint.x == bounds.minX + start * bounds.width)
        XCTAssertTrue(startPoint.x > loginFrame.maxX && startPoint.x < noteFrame.minX)
        XCTAssertFalse(buttons.contains { $0.frame.contains(startPoint) })
        XCTAssertTrue(endPoint.x == startPoint.x - bounds.width / 2)
        dragStart.press(forDuration: 0.1, thenDragTo: dragEnd, withVelocity: .slow, thenHoldForDuration: 0.1)
    }

    private func listColumn() -> XCUIElement {
        let list = app.collectionViews.firstMatch
        XCTAssertTrue(list.waitForExistence(timeout: 20))
        return list
    }

    private func firstItemRow() -> XCUIElement {
        let row = app.cells.element(boundBy: 1)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        return row
    }

    #if DEBUG
    @MainActor
    private func observation(in snapshot: (any XCUIElementSnapshot)?) -> (
        motion: String, pan: String, native: String, finger: String
    ) {
        let missingFinger = "unknown reveal after contact unknown"
        let unknown = ("Filter motion unknown reveal unknown", "unavailable", "unknown", missingFinger)
        guard #available(iOS 18.0, *), let label = snapshot?.label else { return unknown }
        let fields = label.components(separatedBy: " finger ")
        let parts = fields[0].components(separatedBy: " native ")
        let allowed = /(Filter motion (unknown|stationary|departed|returned|redeparted) reveal (unobserved|unplaced|before|during|after|before-during|before-after|during-after|before-during-after))(?: pan (unavailable|unbound|invalidated|armed|recognized))?/
        guard let match = parts.first?.wholeMatch(of: allowed) else { return unknown }
        let samples = /contact (?:unknown drag (?:seen|unknown) unplaced (?:edge|departed|returned|redeparted)|seen drag (?:seen|unknown) before (?:edge|departed|returned|redeparted) after (?:unknown|edge|departed|returned|redeparted))/
        var native = "unknown"
        if parts.count == 2, parts[1].wholeMatch(of: samples) != nil {
            native = parts[1]
        }
        let travel = /(?:left|unknown) reveal after contact (?:seen|unobserved)/
        var finger = missingFinger
        if fields.count == 2, fields[1].wholeMatch(of: travel) != nil {
            finger = fields[1]
        }
        return (String(match.1), String(match.4 ?? "unavailable"), native, finger)
    }
    #endif

    func testFirstChipRestsInsetFromTheListCardLikeBefore() {
        launchFixture()
        let bar = filterBar()
        let first = bar.buttons.firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        XCTAssertEqual(first.frame.minX, firstItemRow().frame.minX + 16, accuracy: 1)
        let count = app.staticTexts["vaultItemCount"]
        XCTAssertTrue(count.waitForExistence(timeout: 10))
        XCTAssertEqual(app.staticTexts.matching(identifier: "vaultItemCount").count, 1)
        XCTAssertTrue(count.label.lowercased() == "4 items")
        let card = firstItemRow().frame
        XCTAssertFalse(count.frame.isEmpty)
        let leading = count.frame.minX - card.minX
        XCTAssertGreaterThanOrEqual(leading, 15)
        XCTAssertLessThanOrEqual(leading, 17)
        XCTAssertEqual(count.frame.minX, card.minX + 16, accuracy: 1)
        XCTAssertLessThan(count.frame.width, card.width / 2)
        attachScreenshot("filter-bar-rest")
    }

    @MainActor
    func testFilterBarSpansTheListColumnAndChipsLeaveAtItsEdge() throws {
        launchFixture(observeMotion: true)
        let bar = filterBar()
        let expectedFrame = if #available(iOS 26.0, *) {
            listColumn().frame
        } else {
            firstItemRow().frame
        }
        XCTAssertEqual(bar.frame.minX, expectedFrame.minX, accuracy: 1)
        XCTAssertEqual(bar.frame.maxX, expectedFrame.maxX, accuracy: 1)
        let leadingButton = bar.buttons.firstMatch
        XCTAssertTrue(leadingButton.waitForExistence(timeout: 10))
        let allChips = bar.buttons.containing(NSPredicate(format: "label BEGINSWITH %@", "All"))
        let matches = allChips.allElementsBoundByAccessibilityElement
        XCTAssertEqual(matches.count, 1)
        let first = try XCTUnwrap(matches.first)
        let restFrame = first.frame
        XCTAssertFalse(restFrame.isEmpty)
        XCTAssertEqual(restFrame, leadingButton.frame)
        let restX = restFrame.minX
        XCTAssertEqual(restX, firstItemRow().frame.minX + 16, accuracy: 1)
        let root = try app.snapshot()
        let bars = descendants(.scrollView, in: root).filter { $0.identifier == "categoryFilterBar" }
        XCTAssertEqual(bars.count, 1)
        let snapshot = try XCTUnwrap(bars.first)
        #if DEBUG
        let initial = observation(in: snapshot)
        #endif
        try dragFromChipGap(in: snapshot, appFrame: root.frame)
        XCTAssertEqual(allChips.count, 1)
        XCTAssertTrue(first.exists)
        let scrolledFrame = first.frame
        XCTAssertFalse(scrolledFrame.isEmpty)
        XCTAssertEqual(scrolledFrame, allChips.element.frame)
        #if DEBUG
        let final = observation(in: try? bar.snapshot())
        XCTContext.runActivity(named: final.motion) { _ in }
        XCTContext.runActivity(named: "Filter pan \(initial.pan) to \(final.pan)") { _ in }
        XCTContext.runActivity(named: "Filter native \(initial.native) to \(final.native)") { _ in }
        XCTContext.runActivity(named: "Filter finger \(final.finger)") { _ in }
        #endif
        XCTAssertLessThan(scrolledFrame.minX, restX)
        attachScreenshot("filter-bar-scrolled")
        for _ in 0..<4 { bar.swipeLeft() }
        let last = bar.buttons.element(boundBy: bar.buttons.count - 1)
        XCTAssertEqual(last.frame.maxX, firstItemRow().frame.maxX - 16, accuracy: 1)
    }
}
