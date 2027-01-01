import AppKit
import SwiftUI
import Testing

@MainActor
enum HostedView {
    static func mount(
        _ content: some View, size: CGSize, style: NSWindow.StyleMask = .borderless
    ) -> (NSWindow, NSView) {
        let controller = NSHostingController(rootView: content.environment(\.accessibilityEnabled, true))
        controller.sizingOptions = []
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size), styleMask: style, backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.sharingType = .none
        window.contentViewController = controller
        window.setContentSize(size)
        window.orderBack(nil)
        return (window, controller.view)
    }

    static func elements(in host: NSView) -> [any NSAccessibilityProtocol] {
        var result: [any NSAccessibilityProtocol] = []
        var visited = Set<ObjectIdentifier>()
        var pending: [Any] = [host]
        while let node = pending.popLast() {
            guard let element = node as? any NSAccessibilityProtocol,
                  visited.insert(ObjectIdentifier(element)).inserted else { continue }
            result.append(element)
            if let view = element as? NSView {
                for subview in view.subviews {
                    pending.append(subview)
                }
            }
            pending.append(contentsOf: element.accessibilityChildren() ?? [])
            if let children = element.accessibilityChildrenInNavigationOrder() as NSArray? {
                for child in children {
                    pending.append(child)
                }
            }
        }
        return result
    }

    static func wait(in host: NSView, pending: () -> SourceLocation?) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while true {
            try await Task.sleep(for: .milliseconds(20))
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            guard let location = pending() else { return }
            let inTime = ContinuousClock.now < deadline
            try #require(inTime, "The mounted view did not settle", sourceLocation: location)
        }
    }
}
