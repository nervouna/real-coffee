import AppKit
import RealCoffeeKit
import SwiftUI

@MainActor
final class VaultViewport {
    struct Position {
        let rowID: String?
        let offset: CGFloat
        let origin: CGFloat

        init(rowID: String? = nil, offset: CGFloat = 0, origin: CGFloat = 0) {
            self.rowID = rowID
            self.offset = offset
            self.origin = origin
        }
    }

    private(set) weak var scrollView: NSScrollView?
    private var rows: [String]?
    private weak var store: VaultStore?
    private let session: UInt64?
    private var scheduled = false
    private(set) var pending: Position?

    init(restoring position: Position? = nil, store: VaultStore? = nil) {
        pending = position
        self.store = store
        session = store?.sessionEpoch
    }

    var position: Position? {
        if let pending { return pending }
        guard let scrollView else { return nil }
        let clip = scrollView.contentView
        let origin = clip.bounds.minY
        guard let rows, let table = scrollView.documentView as? NSTableView,
              table.numberOfRows == rows.count else { return Position(origin: origin) }
        let range = table.rows(in: scrollView.documentVisibleRect)
        guard range.length > 0, rows.indices.contains(range.location) else { return Position(origin: origin) }
        let rect = table.convert(table.rect(ofRow: range.location), to: clip)
        return Position(rowID: rows[range.location], offset: origin - rect.minY, origin: origin)
    }

    func cancel() {
        pending = nil
    }

    func attach(_ scrollView: NSScrollView, rows: [String]?) {
        self.scrollView = scrollView
        self.rows = rows
        guard pending != nil, !scheduled else { return }
        scheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.restore()
        }
    }

    private func restore() {
        defer { scheduled = false }
        guard let pending, let scrollView else { return }
        guard let store, store.status == .unlocked, store.sessionEpoch == session, !store.syncInProgress else {
            cancel()
            return
        }
        scrollView.layoutSubtreeIfNeeded()
        guard self.scrollView === scrollView, self.pending != nil else { return }
        let clip = scrollView.contentView
        guard !clip.bounds.isEmpty, let document = scrollView.documentView, !document.bounds.isEmpty else { return }
        var y = pending.origin
        if let id = pending.rowID, let rows {
            guard let table = document as? NSTableView, table.numberOfRows == rows.count else {
                cancel()
                return
            }
            if let row = rows.firstIndex(where: { $0.utf8.elementsEqual(id.utf8) }) {
                table.scrollRowToVisible(row)
                table.layoutSubtreeIfNeeded()
                let rect = table.convert(table.rect(ofRow: row), to: clip)
                let offset = pending.offset < rect.height ? pending.offset : max(0, rect.height - 1)
                y = rect.minY + offset
            }
        }
        guard self.pending != nil else { return }
        cancel()
        var bounds = clip.bounds
        bounds.origin.y = y
        clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
        scrollView.reflectScrolledClipView(clip)
    }
}

struct VaultScrollMarker: NSViewRepresentable {
    let viewport: VaultViewport
    let rows: [String]?

    final class Anchor: NSView {
        private weak var viewport: VaultViewport?
        private var rows: [String]?

        func connect(to viewport: VaultViewport, rows: [String]?) {
            self.viewport = viewport
            self.rows = rows
            attach()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            attach()
        }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            attach()
        }

        override func layout() {
            super.layout()
            if let viewport, viewport.scrollView == nil || viewport.pending != nil { attach() }
        }

        private func attach() {
            guard let enclosingScrollView else { return }
            viewport?.attach(enclosingScrollView, rows: rows)
        }
    }

    func makeNSView(context: Context) -> Anchor { Anchor(frame: .zero) }

    func updateNSView(_ view: Anchor, context: Context) {
        view.connect(to: viewport, rows: rows)
    }
}
