import AppKit
import SwiftUI

extension View {
    func rowHover() -> some View {
        background(RowHoverProbe())
    }
}

private struct RowHoverProbe: NSViewRepresentable {
    func makeNSView(context: Context) -> RowHoverProbeView {
        RowHoverProbeView()
    }

    func updateNSView(_ nsView: RowHoverProbeView, context: Context) {}
}

private final class RowHoverProbeView: NSView {
    private var tracker: RowHoverTracker?

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, tracker == nil else { return }
        if !attach() {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.tracker == nil else { return }
                self.attach()
            }
        }
    }

    @discardableResult
    private func attach() -> Bool {
        guard let tableView = findTableView() else { return false }
        tracker = RowHoverTracker(tableView: tableView)
        return true
    }

    private func findTableView() -> NSTableView? {
        var ancestor: NSView? = self
        while let node = ancestor {
            if let tableView = firstTableView(in: node) { return tableView }
            ancestor = node.superview
        }
        return nil
    }

    private func firstTableView(in view: NSView) -> NSTableView? {
        for subview in view.subviews {
            if let tableView = subview as? NSTableView { return tableView }
            if let tableView = firstTableView(in: subview) { return tableView }
        }
        return nil
    }
}

private final class RowHoverTracker: NSObject {
    private weak var tableView: NSTableView?
    private weak var highlighted: NSTableRowView?
    private var trackingArea: NSTrackingArea?

    init(tableView: NSTableView) {
        self.tableView = tableView
        super.init()
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        tableView.addTrackingArea(area)
        trackingArea = area
        if let clipView = tableView.enclosingScrollView?.contentView {
            clipView.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(clipBoundsChanged),
                name: NSView.boundsDidChangeNotification,
                object: clipView
            )
        }
    }

    deinit {
        invalidate()
    }

    func invalidate() {
        NotificationCenter.default.removeObserver(self)
        if let trackingArea {
            tableView?.removeTrackingArea(trackingArea)
        }
        trackingArea = nil
        clearHighlight()
    }

    @objc func mouseMoved(with event: NSEvent) {
        guard let tableView else { return }
        highlight(row: tableView.row(at: tableView.convert(event.locationInWindow, from: nil)))
    }

    @objc func mouseEntered(with event: NSEvent) {
        mouseMoved(with: event)
    }

    @objc func mouseExited(with event: NSEvent) {
        clearHighlight()
    }

    @objc private func clipBoundsChanged(_ notification: Notification) {
        clearHighlight()
    }

    private func highlight(row: Int) {
        guard let tableView else { return }
        var target: NSTableRowView?
        if row >= 0, let rowView = tableView.rowView(atRow: row, makeIfNecessary: false), !rowView.isSelected {
            target = rowView
        }
        if let target, target === highlighted, tableView.row(for: target) == row { return }
        clearHighlight()
        guard let target else { return }
        target.wantsLayer = true
        target.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.06).cgColor
        highlighted = target
    }

    private func clearHighlight() {
        highlighted?.layer?.backgroundColor = nil
        highlighted = nil
    }
}
