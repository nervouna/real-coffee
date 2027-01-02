import SwiftUI
import XCTest
@testable import RealCoffeeiOS

final class iOSCardMarkTests: XCTestCase {
    @MainActor
    func testEachRecognizedNetworkHasDistinctHighContrastArtworkInBothAppearances() throws {
        let examples = [
            ("4", "Visa", "card-visa"),
            ("51", "Mastercard", "card-mastercard"),
            ("37", "Amex", "card-american-express"),
            ("6011", "Discover", "card-discover"),
            ("36", "Diners Club", "card-diners-club"),
            ("3528", "JCB", "card-jcb"),
            ("5018", "Maestro", "card-maestro"),
            ("62", "UnionPay", "card-unionpay"),
            ("81", "RuPay", "card-rupay"),
        ]
        var marks = Set<Data>()
        for (prefix, name, expected) in examples {
            XCTAssertEqual(ItemEditorViewModel.cardBrand(for: prefix), name)
            let brand = try XCTUnwrap(iOSCardBrand(name, hasNumber: true) { asset in
                XCTAssertEqual(asset, expected)
                return UIImage(named: asset)
            })
            XCTAssertEqual(brand.name, name)
            XCTAssertNil(brand.brandRow)
            let mark = iOSCardMark(name: name, image: try XCTUnwrap(brand.image, name))
            let light = try pixels(mark, appearance: .light)
            let dark = try pixels(mark, appearance: .dark)
            XCTAssertTrue(light == dark, name)
            XCTAssertTrue(marks.insert(light).inserted, name)
        }
        XCTAssertEqual(marks.count, examples.count)
    }

    @MainActor
    func testAliasesUnknownNamesAndMissingArtworkUseOnlyTheStoredBrand() throws {
        for (stored, expected) in [
            ("  vIsA ", "card-visa"), ("MasterCard", "card-mastercard"),
            ("American Express", "card-american-express"), ("Union Pay", "card-unionpay"),
            ("DinersClub", "card-diners-club"),
        ] {
            let brand = try XCTUnwrap(iOSCardBrand(stored, hasNumber: true) { asset in
                XCTAssertEqual(asset, expected)
                return UIImage(named: asset)
            })
            XCTAssertNotNil(brand.image)
        }
        for (name, hasNumber) in [("Local Visa Alternative", true), ("Visa", false)] {
            let brand = try XCTUnwrap(iOSCardBrand(name, hasNumber: hasNumber) { _ in
                XCTFail("Unexpected artwork lookup")
                return nil
            })
            XCTAssertNil(brand.image)
            XCTAssertEqual(brand.brandRow, name)
        }
        var requested: String?
        let missing = try XCTUnwrap(iOSCardBrand("Amex", hasNumber: true) { asset in
            requested = asset
            return nil
        })
        XCTAssertEqual(requested, "card-american-express")
        XCTAssertEqual(missing.brandRow, "Amex")
        XCTAssertNil(missing.image)
    }

    @MainActor
    private func pixels(_ mark: iOSCardMark, appearance: ColorScheme) throws -> Data {
        let renderer = ImageRenderer(content: mark.environment(\.colorScheme, appearance).environment(\.displayScale, 3))
        renderer.scale = 3
        let image = try XCTUnwrap(renderer.cgImage)
        XCTAssertEqual(image.width, 135)
        XCTAssertEqual(image.height, 90)
        let inner = try XCTUnwrap(image.cropping(to: CGRect(x: 12, y: 12, width: 111, height: 66)))
        var samples = Data(count: inner.width * inner.height)
        try samples.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            let context = try XCTUnwrap(CGContext(
                data: bytes.baseAddress, width: inner.width, height: inner.height, bitsPerComponent: 8,
                bytesPerRow: inner.width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
            ))
            context.draw(inner, in: CGRect(x: 0, y: 0, width: CGFloat(inner.width), height: CGFloat(inner.height)))
        }
        XCTAssertGreaterThan(samples.filter { $0 < 145 }.count, 100)
        XCTAssertGreaterThan(samples.filter { $0 > 235 }.count, 100)
        return samples
    }
}
