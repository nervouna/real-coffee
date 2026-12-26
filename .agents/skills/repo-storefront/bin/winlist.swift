// List windows (including off-screen and background ones) for `screencapture -l <id>`.
// Usage: winlist [owner-name]   prints: id, owner, layer, onscreen, WxH, title
import CoreGraphics
import Foundation

let owner = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ""
let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
for w in list {
    let o = w[kCGWindowOwnerName as String] as? String ?? ""
    guard owner.isEmpty || o == owner else { continue }
    let b = w[kCGWindowBounds as String] as? [String: Any] ?? [:]
    let id = w[kCGWindowNumber as String] as? Int ?? 0
    let layer = w[kCGWindowLayer as String] as? Int ?? 0
    let onscreen = w[kCGWindowIsOnscreen as String] as? Bool ?? false
    let width = b["Width"] as? Double ?? 0, height = b["Height"] as? Double ?? 0
    let title = w[kCGWindowName as String] as? String ?? ""
    print("\(id)\t\(o)\tlayer=\(layer)\tonscreen=\(onscreen)\t\(Int(width))x\(Int(height))\t\(title)")
}
