import AppKit

final class QuickAccessCopyPanel: NSPanel {
    let label = NSTextField(labelWithString: "")

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    convenience init(notice: QuickAccessCopyNotice, screen: NSScreen?) {
        self.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .floating
        isFloatingPanel = true
        hidesOnDeactivate = false
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        sharingType = .none
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]

        label.stringValue = notice.message
        label.font = .systemFont(ofSize: 14, weight: .medium)
        label.sizeToFit()
        label.setFrameOrigin(NSPoint(x: 18, y: 12))
        let size = NSSize(width: label.frame.width + 36, height: label.frame.height + 24)
        let visible = screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(origin: .zero, size: size)
        let origin = NSPoint(x: visible.midX - size.width / 2, y: visible.minY + 56)
        setFrame(NSRect(origin: origin, size: size), display: false)

        let background = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        background.material = .hudWindow
        background.state = .active
        background.blendingMode = .behindWindow
        background.wantsLayer = true
        background.layer?.cornerRadius = 12
        background.layer?.masksToBounds = true
        background.addSubview(label)
        contentView = background
    }
}
