import AppKit

/// Borderless symbol button for the HUD. Never takes keyboard focus and reacts to the first click
/// even when the window is inactive.
final class HUDButton: NSButton {
    convenience init(symbol: String, size: CGFloat, label: String) {
        self.init(frame: .zero)
        isBordered = false
        bezelStyle = .regularSquare
        imagePosition = .imageOnly
        imageScaling = .scaleNone
        contentTintColor = .white
        refusesFirstResponder = true
        symbolConfiguration = .init(pointSize: size, weight: .semibold)
        setSymbol(symbol, label: label)
        alphaValue = 0.85
    }

    private var symbol = ""

    func setSymbol(_ name: String, label: String) {
        guard name != symbol else { return }
        symbol = name
        image = NSImage(systemSymbolName: name, accessibilityDescription: label)
        setAccessibilityLabel(label)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) { alphaValue = 1 }
    override func mouseExited(with event: NSEvent) { alphaValue = 0.85 }
}

private final class HUDSlider: NSSlider {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Floating, blurred two-row control panel: time + timeline on top, transport and settings below.
final class ControlBar: NSVisualEffectView {
    static let height: CGFloat = 78

    let timeline = TimelineView()
    var onPlayPause: () -> Void = {}
    var onSkip: (Double) -> Void = { _ in }
    var onVolume: (Float) -> Void = { _ in }
    var onMute: () -> Void = {}
    var onSubtitle: (Int) -> Void = { _ in }          // track index, -1 = off

    private let elapsedLabel = ControlBar.timeLabel(alignment: .left)
    private let remainingLabel = ControlBar.timeLabel(alignment: .right)
    private let backButton = HUDButton(symbol: "gobackward.10", size: 17, label: "Back 10 seconds")
    private let playButton = HUDButton(symbol: "pause.fill", size: 24, label: "Pause")
    private let forwardButton = HUDButton(symbol: "goforward.10", size: 17, label: "Forward 10 seconds")
    private let volumeButton = HUDButton(symbol: "speaker.wave.2.fill", size: 14, label: "Mute")
    private let volumeSlider = HUDSlider(value: 1, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let subtitleMenu = NSPopUpButton()
    private var showRemaining = true

    override init(frame: NSRect) {
        super.init(frame: frame)
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.masksToBounds = true
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor

        for v in [elapsedLabel, remainingLabel, timeline, backButton, playButton, forwardButton,
                  volumeButton, volumeSlider, subtitleMenu] as [NSView] { addSubview(v) }

        backButton.target = self; backButton.action = #selector(back)
        playButton.target = self; playButton.action = #selector(playPause)
        forwardButton.target = self; forwardButton.action = #selector(forward)
        volumeButton.target = self; volumeButton.action = #selector(mute)

        volumeSlider.controlSize = .small
        volumeSlider.isContinuous = true
        volumeSlider.trackFillColor = .white
        volumeSlider.refusesFirstResponder = true
        volumeSlider.target = self
        volumeSlider.action = #selector(volumeChanged)
        volumeSlider.setAccessibilityLabel("Volume")

        subtitleMenu.controlSize = .small
        subtitleMenu.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        subtitleMenu.refusesFirstResponder = true
        subtitleMenu.target = self
        subtitleMenu.action = #selector(subtitleChosen)

        remainingLabel.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(toggleRemaining)))
        remainingLabel.toolTip = "Click to switch between remaining and total time"
    }

    required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    private static func timeLabel(alignment: NSTextAlignment) -> NSTextField {
        let l = NSTextField(labelWithString: "0:00:00")
        l.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        l.textColor = NSColor.white.withAlphaComponent(0.9)
        l.alignment = alignment
        return l
    }

    override func layout() {
        super.layout()
        let w = bounds.width, pad: CGFloat = 14
        let labelW: CGFloat = 62
        let topY: CGFloat = 46
        elapsedLabel.frame = NSRect(x: pad, y: topY + 4, width: labelW, height: 16)
        remainingLabel.frame = NSRect(x: w - pad - labelW, y: topY + 4, width: labelW, height: 16)
        timeline.frame = NSRect(x: elapsedLabel.frame.maxX + 6, y: topY, width: remainingLabel.frame.minX - elapsedLabel.frame.maxX - 12, height: 24)

        let rowY: CGFloat = 8
        backButton.frame = NSRect(x: pad - 4, y: rowY, width: 34, height: 34)
        playButton.frame = NSRect(x: backButton.frame.maxX + 4, y: rowY - 1, width: 38, height: 36)
        forwardButton.frame = NSRect(x: playButton.frame.maxX + 4, y: rowY, width: 34, height: 34)

        subtitleMenu.sizeToFit()
        let menuW = min(subtitleMenu.frame.width, max(w * 0.3, 120))
        subtitleMenu.frame = NSRect(x: w - pad - menuW, y: rowY + 6, width: menuW, height: 22)
        let showSlider = w >= 520
        volumeSlider.isHidden = !showSlider
        volumeSlider.frame = NSRect(x: subtitleMenu.frame.minX - 16 - 80, y: rowY + 8, width: 80, height: 18)
        let volX = showSlider ? volumeSlider.frame.minX - 30 : subtitleMenu.frame.minX - 40
        volumeButton.frame = NSRect(x: volX, y: rowY + 3, width: 28, height: 28)
    }

    // MARK: State

    func update(time: Double, duration: Double, playing: Bool, volume: Float, muted: Bool) {
        if timeline.duration < duration { timeline.duration = duration }
        timeline.position = time
        let shown = timeline.displayedValue
        elapsedLabel.stringValue = formatTime(shown)
        remainingLabel.stringValue = showRemaining ? "-" + formatTime(max(duration - shown, 0)) : formatTime(duration)
        playButton.setSymbol(playing ? "pause.fill" : "play.fill", label: playing ? "Pause" : "Play")

        let symbol = ControlBar.volumeSymbol(volume, muted: muted)
        volumeButton.setSymbol(symbol, label: muted ? "Unmute" : "Mute")
        if NSEvent.pressedMouseButtons == 0, abs(volumeSlider.floatValue - volume) > 0.001 {
            volumeSlider.floatValue = volume
        }
    }

    static func volumeSymbol(_ volume: Float, muted: Bool) -> String {
        switch muted ? -1 : volume {
        case ..<0: return "speaker.slash.fill"
        case ..<0.01: return "speaker.fill"
        case ..<0.34: return "speaker.wave.1.fill"
        case ..<0.67: return "speaker.wave.2.fill"
        default: return "speaker.wave.3.fill"
        }
    }

    func setSubtitles(_ labels: [String], selected: Int?) {
        subtitleMenu.removeAllItems()
        subtitleMenu.addItem(withTitle: "Subtitles Off")
        labels.forEach { subtitleMenu.addItem(withTitle: $0) }
        subtitleMenu.selectItem(at: (selected ?? -1) + 1)
        needsLayout = true
    }

    func setSelectedSubtitle(_ selected: Int?) {
        subtitleMenu.selectItem(at: (selected ?? -1) + 1)
        needsLayout = true
    }

    // MARK: Actions

    @objc private func back() { onSkip(-10) }
    @objc private func forward() { onSkip(10) }
    @objc private func playPause() { onPlayPause() }
    @objc private func mute() { onMute() }
    @objc private func volumeChanged() { onVolume(volumeSlider.floatValue) }
    @objc private func subtitleChosen() { onSubtitle(subtitleMenu.indexOfSelectedItem - 1) }
    @objc private func toggleRemaining() { showRemaining.toggle() }
}
