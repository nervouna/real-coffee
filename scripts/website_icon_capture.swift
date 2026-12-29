import Foundation
import ImageIO
import UniformTypeIdentifiers

let input = URL(fileURLWithPath: CommandLine.arguments[1]) as CFURL
let output = URL(fileURLWithPath: CommandLine.arguments[2]) as CFURL
let form = CommandLine.arguments[3]
let region = CommandLine.arguments[4]
let png = UTType.png.identifier as CFString

func validDimensions(width: Int, height: Int, form: String, region: String) -> Bool {
    if form == "mac" {
        let size = region == "detail" ? (560, 84) : (320, 128)
        return (width, height) == size || (width, height) == (size.0 * 2, size.1 * 2)
    }
    guard ["iphone", "ipad"].contains(form) else { return false }
    let scale = form == "iphone" ? 3 : 2
    let widths = form == "iphone" ? 720...1350 : 400...2800
    let heights = region == "detail" ? 84...84 : 64...200
    return widths.contains(width) && width > height
        && height >= heights.lowerBound * scale && height <= heights.upperBound * scale
}

guard ["list", "detail"].contains(region),
      let source = CGImageSourceCreateWithURL(input, nil),
      CGImageSourceGetCount(source) == 1,
      CGImageSourceGetType(source) as String? == UTType.png.identifier,
      let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = info[kCGImagePropertyPixelWidth] as? Int,
      let height = info[kCGImagePropertyPixelHeight] as? Int,
      validDimensions(width: width, height: height, form: form, region: region),
      let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
      CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
      image.width == width, image.height == height,
      let destination = CGImageDestinationCreateWithURL(output, png, 1, nil)
else { exit(1) }

CGImageDestinationAddImage(destination, image, nil)
guard CGImageDestinationFinalize(destination) else { exit(1) }
