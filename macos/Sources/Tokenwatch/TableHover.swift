import AppKit
import SwiftUI

extension View {
    func rowHover() -> some View {
        background(RowHoverProbe())
    }
}

private func rowHoverLog(_ message: @autoclosure () -> String) {
    guard UserDefaults.standard.bool(forKey: "RowHoverDebug") else { return }
    NSLog("[RowHover] %@", message())
}

private struct RowHoverProbe: NSViewRepresentable {
    func makeNSView(context: Context) -> RowHoverProbeView {
        RowHoverProbeView()
    }

    func updateNSView(_ nsView: RowHoverProbeView, context: Context) {}
}

private final class RowHoverProbeView: NSView {
    private static let attemptDelays: [TimeInterval] = [0, 0.05, 0.2, 0.5, 1.0]

    private var tracker: RowHoverTracker?
    private var pendingAttempt: DispatchWorkItem?

    deinit {
        detach()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        detach()
        if window != nil {
            scheduleAttach()
        }
    }

    override func layout() {
        super.layout()
        guard window != nil else { return }
        if let tracker, isTrackerCurrent(tracker) { return }
        tracker?.invalidate()
        tracker = nil
        scheduleAttach()
    }

    private func scheduleAttach() {
        guard pendingAttempt == nil else { return }
        runAttempt(0)
    }

    private func runAttempt(_ index: Int) {
        // Attach runs asynchronously so the view hierarchy is never mutated during layout.
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingAttempt = nil
            if self.attach(attempt: index + 1) { return }
            if index + 1 < RowHoverProbeView.attemptDelays.count {
                self.runAttempt(index + 1)
            }
        }
        pendingAttempt = work
        DispatchQueue.main.asyncAfter(deadline: .now() + RowHoverProbeView.attemptDelays[index], execute: work)
    }

    @discardableResult
    private func attach(attempt: Int) -> Bool {
        if let tracker, isTrackerCurrent(tracker) { return true }
        tracker?.invalidate()
        tracker = nil
        guard let window, let tableView = findTableView() else {
            rowHoverLog("table not found on attempt \(attempt)")
            return false
        }
        rowHoverLog("table found on attempt \(attempt)")
        tracker = RowHoverTracker(tableView: tableView, window: window)
        return true
    }

    private func detach() {
        pendingAttempt?.cancel()
        pendingAttempt = nil
        tracker?.invalidate()
        tracker = nil
    }

    private var centerInWindow: NSPoint {
        convert(NSPoint(x: bounds.midX, y: bounds.midY), to: nil)
    }

    private func isTrackerCurrent(_ tracker: RowHoverTracker) -> Bool {
        guard let window, let tableView = tracker.tableView, tableView.window === window else {
            return false
        }
        let host = tableView.enclosingScrollView ?? tableView
        return host.convert(host.bounds, to: nil).contains(centerInWindow)
    }

    private func findTableView() -> NSTableView? {
        guard let root = window?.contentView else { return nil }
        let center = centerInWindow
        var best: (table: NSTableView, distance: CGFloat, area: CGFloat)?
        for table in tableViews(in: root) where !table.isHiddenOrHasHiddenAncestor {
            let host = table.enclosingScrollView ?? table
            let frame = host.convert(host.bounds, to: nil)
            let candidate = (
                table: table,
                distance: distance(from: center, to: frame),
                area: frame.width * frame.height
            )
            if let current = best {
                let closer = candidate.distance < current.distance
                let sameDistanceSmaller = candidate.distance == current.distance && candidate.area < current.area
                guard closer || sameDistanceSmaller else { continue }
            }
            best = candidate
        }
        return best?.table
    }

    private func tableViews(in view: NSView) -> [NSTableView] {
        var result: [NSTableView] = []
        for subview in view.subviews {
            if let table = subview as? NSTableView {
                result.append(table)
            }
            result += tableViews(in: subview)
        }
        return result
    }

    private func distance(from point: NSPoint, to rect: NSRect) -> CGFloat {
        let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
        let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
        return hypot(dx, dy)
    }
}

private final class RowHoverTracker: NSObject {
    weak var tableView: NSTableView?

    private let overlay = RowHoverOverlayView(frame: .zero)
    private var hoveredRow = -1
    private var loggedFirstHit = false
    private var monitor: Any?
    private var trackingArea: NSTrackingArea?
    private var observers: [NSObjectProtocol] = []

    init(tableView: NSTableView, window: NSWindow) {
        self.tableView = tableView
        super.init()

        // Without this, the window never delivers mouseMoved events to the local monitor.
        window.acceptsMouseMovedEvents = true

        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        tableView.addTrackingArea(area)
        trackingArea = area

        let center = NotificationCenter.default
        if let clipView = tableView.enclosingScrollView?.contentView {
            clipView.postsBoundsChangedNotifications = true
            observers.append(center.addObserver(forName: NSView.boundsDidChangeNotification, object: clipView, queue: .main) { [weak self] _ in
                self?.setHoveredRow(-1)
            })
        }
        tableView.postsFrameChangedNotifications = true
        observers.append(center.addObserver(forName: NSView.frameDidChangeNotification, object: tableView, queue: .main) { [weak self] _ in
            self?.setHoveredRow(-1)
        })

        monitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
            self?.handleMouseMoved(event)
            return event
        }
        rowHoverLog("monitor installed")
    }

    deinit {
        invalidate()
    }

    func invalidate() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
        monitor = nil
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        if let trackingArea {
            tableView?.removeTrackingArea(trackingArea)
        }
        trackingArea = nil
        setHoveredRow(-1)
    }

    @objc func mouseExited(with event: NSEvent) {
        setHoveredRow(-1)
    }

    private func handleMouseMoved(_ event: NSEvent) {
        guard let tableView, let window = tableView.window, event.window === window else { return }
        if !loggedFirstHit {
            loggedFirstHit = true
            rowHoverLog("first mouse move hit")
        }
        let point = tableView.convert(event.locationInWindow, from: nil)
        let row = tableView.visibleRect.contains(point) ? tableView.row(at: point) : -1
        setHoveredRow(row)
    }

    private func setHoveredRow(_ row: Int) {
        guard let tableView else { return }
        let target = row >= 0 && row < tableView.numberOfRows && !tableView.isRowSelected(row) ? row : -1
        if target != hoveredRow {
            rowHoverLog("hovered row \(hoveredRow) -> \(target)")
            hoveredRow = target
        }
        guard target >= 0 else {
            overlay.removeFromSuperview()
            return
        }
        overlay.frame = tableView.rect(ofRow: target).insetBy(dx: 4, dy: 1)
        if overlay.superview !== tableView {
            tableView.addSubview(overlay, positioned: .above, relativeTo: nil)
        }
    }
}

private final class RowHoverOverlayView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshColor()
    }

    private func configure() {
        wantsLayer = true
        layer?.cornerRadius = 4
        refreshColor()
    }

    private func refreshColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor
        }
    }
}
