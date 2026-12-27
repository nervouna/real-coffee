import UIKit
import XCTest

final class iOSVaultToolbarTests: XCTestCase {
    @MainActor
    func testVaultToolbarKeepsLockAwayFromNewItem() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-rcUITestFixture"]
        app.launch()

        let bar = app.navigationBars["Vault"]
        XCTAssertTrue(bar.waitForExistence(timeout: 20))
        let folders = bar.buttons["All Folders"]
        let lock = bar.buttons["Lock Vault"]
        let sort = bar.buttons["Sort"]
        let addItem = bar.buttons["New Item"]
        let buttons = [folders, lock, sort, addItem]
        for button in buttons {
            XCTAssertTrue(button.isHittable)
        }

        let bounds = bar.frame
        XCTAssertLessThan(folders.frame.midX, lock.frame.midX)
        XCTAssertLessThan(lock.frame.midX, bounds.midX)
        XCTAssertGreaterThan(sort.frame.midX, bounds.midX)
        XCTAssertLessThan(sort.frame.midX, addItem.frame.midX)
        XCTAssertLessThan(lock.frame.maxX, sort.frame.minX)

        #if VAULT_TOOLBAR_REVIEW
        let filter = app.scrollViews["categoryFilterBar"]
        XCTAssertTrue(filter.waitForExistence(timeout: 10))
        let row = buttons.reduce(CGRect.null) { $0.union($1.frame) }
        try attachToolbar(bar, row: row, above: filter.frame.minY)
        #endif

        sort.tap()
        let byDate = app.buttons["Date Created"]
        XCTAssertTrue(byDate.waitForExistence(timeout: 5))
        byDate.tap()

        addItem.tap()
        let login = app.buttons["New Login"]
        XCTAssertTrue(login.waitForExistence(timeout: 5))
        login.tap()
        let editor = app.navigationBars["New Item"]
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        editor.buttons["Cancel"].tap()

        lock.tap()
        XCTAssertTrue(app.navigationBars["Locked"].waitForExistence(timeout: 10))
        XCTAssertFalse(addItem.exists)
    }

    #if VAULT_TOOLBAR_REVIEW
    @MainActor
    private func attachToolbar(_ bar: XCUIElement, row: CGRect, above limit: CGFloat) throws {
        let bounds = bar.frame
        let band = row.insetBy(dx: 0, dy: -5).intersection(bounds)
        XCTAssertFalse(band.isEmpty)
        XCTAssertLessThanOrEqual(band.height, 80)
        XCTAssertLessThanOrEqual(band.maxY, limit)
        let image = try XCTUnwrap(bar.screenshot().image.cgImage)
        XCTAssertEqual(bar.frame, bounds)
        let scale = CGFloat(image.width) / bounds.width
        XCTAssertEqual(CGFloat(image.height), bounds.height * scale, accuracy: 2)
        let pixels = CGRect(
            x: 0,
            y: (band.minY - bounds.minY) * scale,
            width: CGFloat(image.width),
            height: band.height * scale
        )
        let strip = try XCTUnwrap(image.cropping(to: pixels.integral))
        let data = try XCTUnwrap(UIImage(cgImage: strip).pngData())
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
        attachment.name = "vault-toolbar"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
    #endif
}
