import AppKit

/// Seek bar: click anywhere to jump, drag to scrub, hover to preview a time.
/// Seeking is reported once, on mouse-up, so a drag doesn't queue dozens of seeks.
final class TimelineView: NSView {
    var duration: Double = 1 { didSet { needsDisplay = true } }
    /// Playback position, ignored while the user is scrubbing.
    var position: Double = 0 { didSet { if !isScrubbing && oldValue != position { needsDisplay = true } } }
    /// Called on mouse-up with the chosen time.
    var onSeek: ((Double) -> Void)?
    /// Called while hovering or scrubbing with (time, x in this view), or nil when the pointer leaves.
    var onPreview: ((Double, CGFloat)?) -> Void = { _ in }

    private(set) var isScrubbing = false
    private var scrubValue: Double = 0
    private var hoverX: CGFloat?

    /// Position shown by the bar: the scrub point while dragging, otherwise playback.
    var displayedValue: Double { isScrubbing ? scrubValue : position }

    private let inset: CGFloat = 7          // room for the knob at both ends

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityRole(.slider)
        setAccessibilityLabel("Timeline")
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    private var trackRect: CGRect {
        CGRect(x: inset, y: bounds.midY, width: max(bounds.width - inset * 2, 1), height: 0)
    }

    func value(atX x: CGFloat) -> Double {
        let r = trackRect
        let f = Double(min(max((x - r.minX) / r.width, 0), 1))
        return f * max(duration, 0)
    }

    private func x(for value: Double) -> CGFloat {
        let r = trackRect
        return r.minX + r.width * CGFloat(duration > 0 ? min(max(value / duration, 0), 1) : 0)
    }

    // MARK: Mouse

    override func mouseEntered(with event: NSEvent) { hover(event) }
    override func mouseMoved(with event: NSEvent) { hover(event) }

    override func mouseExited(with event: NSEvent) {
        hoverX = nil
        if !isScrubbing { onPreview(nil) }
        needsDisplay = true
    }

    private func hover(_ event: NSEvent) {
        let x = convert(event.locationInWindow, from: nil).x
        hoverX = x
        if !isScrubbing { onPreview((value(atX: x), x)) }
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        isScrubbing = true
        scrub(event)
    }

    override func mouseDragged(with event: NSEvent) { scrub(event) }

    override func mouseUp(with event: NSEvent) {
        guard isScrubbing else { return }
        scrub(event)
        isScrubbing = false
        position = scrubValue
        if hoverX == nil { onPreview(nil) }
        onSeek?(scrubValue)
    }

    private func scrub(_ event: NSEvent) {
        let x = convert(event.locationInWindow, from: nil).x
        scrubValue = value(atX: x)
        onPreview((scrubValue, self.x(for: scrubValue)))
        needsDisplay = true
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        let active = isScrubbing || hoverX != nil
        let h: CGFloat = active ? 6 : 4
        let r = trackRect
        let track = CGRect(x: r.minX, y: r.midY - h / 2, width: r.width, height: h)
        NSColor.white.withAlphaComponent(0.25).setFill()
        NSBezierPath(roundedRect: track, xRadius: h / 2, yRadius: h / 2).fill()

        if let hx = hoverX, !isScrubbing {        // preview of where a click would land
            var ghost = track
            ghost.size.width = min(max(hx, r.minX), r.maxX) - r.minX
            NSColor.white.withAlphaComponent(0.2).setFill()
            NSBezierPath(roundedRect: ghost, xRadius: h / 2, yRadius: h / 2).fill()
        }

        let px = x(for: displayedValue)
        var played = track
        played.size.width = px - r.minX
        NSColor.white.setFill()
        NSBezierPath(roundedRect: played, xRadius: h / 2, yRadius: h / 2).fill()

        if active {
            let k: CGFloat = isScrubbing ? 8 : 6.5
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.4)
            shadow.shadowBlurRadius = 3
            NSGraphicsContext.saveGraphicsState()
            shadow.set()
            NSColor.white.setFill()
            NSBezierPath(ovalIn: CGRect(x: px - k, y: r.midY - k, width: k * 2, height: k * 2)).fill()
            NSGraphicsContext.restoreGraphicsState()
        }
        setAccessibilityValue(formatTime(displayedValue))
    }
}
