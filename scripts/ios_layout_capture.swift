import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let arguments = CommandLine.arguments
guard arguments.count == 3, let width = Int(arguments[1]), let height = Int(arguments[2]),
      (900...2064).contains(width), (1000...2730).contains(height),
      let data = try FileHandle.standardInput.readToEnd(),
      data.count <= 4_000_000,
      let source = CGImageSourceCreateWithData(data as CFData, nil),
      CGImageSourceGetType(source) as String? == UTType.png.identifier,
      CGImageSourceGetCount(source) == 1,
      let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      info[kCGImagePropertyPixelWidth] as? Int == width,
      info[kCGImagePropertyPixelHeight] as? Int == height,
      let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
      image.width == width, image.height == height,
      CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
      let space = CGColorSpace(name: CGColorSpace.sRGB),
      let context = CGContext(
          data: nil, width: width, height: height, bitsPerComponent: 8,
          bytesPerRow: width * 4, space: space,
          bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
      )
else { exit(1) }

context.setBlendMode(.copy)
context.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
guard let bytes = context.data, CGImageSourceGetStatus(source) == .statusComplete else { exit(1) }
try FileHandle.standardOutput.write(contentsOf: Data(bytes: bytes, count: width * height * 4))
