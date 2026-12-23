import Foundation
import ImageIO
import UniformTypeIdentifiers

let input = URL(fileURLWithPath: CommandLine.arguments[1]) as CFURL
let output = URL(fileURLWithPath: CommandLine.arguments[2]) as CFURL
let png = UTType.png.identifier as CFString

guard let source = CGImageSourceCreateWithURL(input, nil),
      CGImageSourceGetCount(source) == 1,
      CGImageSourceGetType(source) as String? == UTType.png.identifier,
      let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
      image.width <= 2400,
      image.height <= 360,
      image.width >= 4 * image.height,
      let destination = CGImageDestinationCreateWithURL(output, png, 1, nil)
else { exit(1) }

CGImageDestinationAddImage(destination, image, nil)
guard CGImageDestinationFinalize(destination) else { exit(1) }
