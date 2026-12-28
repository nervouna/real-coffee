import UIKit
import XCTest

final class iOSVaultToolbarTests: XCTestCase {
    @MainActor
    func testVaultToolbarKeepsLockAwayFromNewItem() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-rcUITestFixture"]
        app.launch()

        let title = "Vault"
        let bar = app.navigationBars[title]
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
        let lockFrame = lock.frame
        let sortFrame = sort.frame
        XCTAssertLessThan(folders.frame.midX, lockFrame.midX)
        XCTAssertLessThan(lockFrame.midX, bounds.midX)
        XCTAssertGreaterThan(sortFrame.midX, bounds.midX)
        XCTAssertLessThan(sortFrame.midX, addItem.frame.midX)
        XCTAssertLessThan(lockFrame.maxX, sortFrame.minX)

        let font = UIFont.preferredFont(forTextStyle: .headline)
        let titleWidth = (title as NSString).size(withAttributes: [.font: font]).width.rounded(.up)
        let minimumButtonWidth: CGFloat = 44
        let lockEdge = lockFrame.midX + max(minimumButtonWidth, lockFrame.width) / 2
        let sortEdge = sortFrame.midX - max(minimumButtonWidth, sortFrame.width) / 2
        let titlePadding: CGFloat = 12
        XCTAssertGreaterThanOrEqual(sortEdge - lockEdge, titleWidth + 2 * titlePadding)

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
