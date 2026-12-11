import AppKit
import AVFoundation

/// Video + subtitle overlay + auto-hiding control bar.
final class PlayerView: NSView {
    let engine: PlaybackEngine
    let subtitleTracks: [SubtitleTrack]
    private(set) var selectedSubtitle: Int?            // index into subtitleTracks
    private let subtitleLayer = CALayer()
    private let osdLayer = CATextLayer()
    private let controls = NSVisualEffectView()
    private let playButton = NSButton()
    let timeline = TimelineView()
    private let previewBubble = NSTextField(labelWithString: "")
    private let timeLabel = NSTextField(labelWithString: "0:00:00 / 0:00:00")
    private let subtitleMenu = NSPopUpButton()
    private var lastSubtitleKey = ""
    private var lastMouseMove = Date()
    private var osdUntil = Date.distantPast
    private var timer: Timer?

    init(engine: PlaybackEngine, subtitles: [SubtitleTrack], initialSubtitle: Int?) {
        self.engine = engine
        self.subtitleTracks = subtitles
        self.selectedSubtitle = initialSubtitle
        super.init(frame: NSRect(x: 0, y: 0, width: 960, height: 540))
        wantsLayer = true
        layer = CALayer()
        layer?.backgroundColor = CGColor.black
        layer?.addSublayer(engine.videoLayer)
        layer?.addSublayer(subtitleLayer)
        osdLayer.fontSize = 18
        osdLayer.foregroundColor = CGColor.white
        osdLayer.backgroundColor = CGColor(gray: 0, alpha: 0.55)
        osdLayer.cornerRadius = 6
        osdLayer.alignmentMode = .center
        osdLayer.isHidden = true
        layer?.addSublayer(osdLayer)
        setupControls()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer!, forMode: .common)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func setupControls() {
        controls.material = .hudWindow
        controls.blendingMode = .withinWindow
        controls.state = .active
        controls.wantsLayer = true
        controls.layer?.cornerRadius = 10
        addSubview(controls)

        playButton.bezelStyle = .regularSquare
        playButton.isBordered = false
        playButton.image = NSImage(systemSymbolName: "pause.fill", accessibilityDescription: "Pause")
        playButton.target = self
        playButton.action = #selector(togglePlay)
        controls.addSubview(playButton)

        timeline.duration = max(engine.duration, 1)
        timeline.onSeek = { [weak self] t in
            self?.engine.seek(to: t)
            self?.lastMouseMove = Date()
        }
        timeline.onPreview = { [weak self] p in self?.showPreview(p) }
        controls.addSubview(timeline)

        previewBubble.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        previewBubble.textColor = .white
        previewBubble.alignment = .center
        previewBubble.wantsLayer = true
        previewBubble.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.75).cgColor
        previewBubble.layer?.cornerRadius = 5
        previewBubble.isHidden = true
        addSubview(previewBubble)

        timeLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        timeLabel.textColor = .white
        timeLabel.alignment = .right
        controls.addSubview(timeLabel)

        subtitleMenu.target = self
        subtitleMenu.action = #selector(subtitleChosen)
        subtitleMenu.addItem(withTitle: "Subtitles: Off")
        for t in subtitleTracks { subtitleMenu.addItem(withTitle: t.label) }
        subtitleMenu.selectItem(at: (selectedSubtitle ?? -1) + 1)
        subtitleMenu.controlSize = .small
        controls.addSubview(subtitleMenu)

        // Controls must never take keyboard focus, or they would eat space/arrow keys.
        for c in [playButton, subtitleMenu] as [NSControl] { c.refusesFirstResponder = true }
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        engine.videoLayer.frame = bounds
        subtitleLayer.frame = bounds
        CATransaction.commit()
        let w = min(bounds.width - 24, 900)
        controls.frame = NSRect(x: (bounds.width - w) / 2, y: 12, width: w, height: 40)
        playButton.frame = NSRect(x: 8, y: 6, width: 28, height: 28)
        subtitleMenu.sizeToFit()
        let menuW = min(subtitleMenu.frame.width, 220)
        subtitleMenu.frame = NSRect(x: w - menuW - 8, y: 8, width: menuW, height: 24)
        timeLabel.frame = NSRect(x: subtitleMenu.frame.minX - 138, y: 12, width: 130, height: 16)
        timeline.frame = NSRect(x: 40, y: 8, width: max(20, timeLabel.frame.minX - 46), height: 24)
        lastSubtitleKey = ""
        tick()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseMoved(with event: NSEvent) { revealControls() }

    /// Shows the control bar and restarts its idle timer.
    func revealControls() {
        lastMouseMove = Date()
        tick()
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { window?.toggleFullScreen(nil) }
    }

    /// Rect the picture occupies inside the view (aspect fit).
    var videoRect: CGRect {
        guard let v = engine.videoTrack, v.displayWidth > 0, v.displayHeight > 0 else { return bounds }
        return AVMakeRect(aspectRatio: CGSize(width: v.displayWidth, height: v.displayHeight), insideRect: bounds)
    }

    // MARK: Actions

    @objc func togglePlay() {
        engine.togglePause()
        showOSD(engine.isPlaying ? "Play" : "Pause")
    }

    /// Floating time label above the timeline while hovering or scrubbing.
    private func showPreview(_ p: (time: Double, x: CGFloat)?) {
        guard let p else { previewBubble.isHidden = true; return }
        previewBubble.stringValue = formatTime(p.time)
        let size = CGSize(width: 64, height: 18)
        let anchor = timeline.convert(CGPoint(x: p.x, y: timeline.bounds.maxY), to: self)
        let x = min(max(anchor.x - size.width / 2, 4), bounds.width - size.width - 4)
        previewBubble.frame = CGRect(origin: CGPoint(x: x, y: controls.frame.maxY + 6), size: size)
        previewBubble.isHidden = false
    }

    @objc private func subtitleChosen() {
        selectSubtitle(subtitleMenu.indexOfSelectedItem - 1)
    }

    func selectSubtitle(_ i: Int) {
        selectedSubtitle = (i >= 0 && i < subtitleTracks.count) ? i : nil
        subtitleMenu.selectItem(at: (selectedSubtitle ?? -1) + 1)
        showOSD(selectedSubtitle.map { "Subtitles: " + subtitleTracks[$0].label } ?? "Subtitles: Off")
        lastSubtitleKey = ""
    }

    func seek(by delta: Double) {
        let t = engine.currentTime + delta
        engine.seek(to: t)
        showOSD("\(delta > 0 ? "»" : "«") \(formatTime(t))")
    }

    func jump(toFraction f: Double) {
        let t = engine.duration * min(max(f, 0), 1)
        engine.seek(to: t)
        showOSD(formatTime(t))
    }

    func changeVolume(by delta: Float) {
        engine.audioRenderer.isMuted = false
        engine.volume += delta
        showOSD("Volume \(Int((engine.volume * 100).rounded()))%")
    }

    @objc func toggleMute() {
        engine.audioRenderer.isMuted.toggle()
        showOSD(engine.audioRenderer.isMuted ? "Muted" : "Unmuted")
    }

    @objc func cycleSubtitles() {
        let next = (selectedSubtitle ?? -1) + 1
        selectSubtitle(next >= subtitleTracks.count ? -1 : next)
    }

    @objc func toggleFullScreen() { window?.toggleFullScreen(nil) }

    /// Handles a player hotkey. Called from the window-level key monitor in `AppDelegate`, so it works
    /// no matter which control has focus. Returns false for keys the player doesn't use.
    func handleKey(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .control, .option])
        let shift = event.modifierFlags.contains(.shift)
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if mods == [.command, .control] && key == "f" {        // ⌃⌘F, the standard full-screen shortcut
            toggleFullScreen()
            return true
        }
        guard mods.isEmpty else { return false }               // leave ⌘Q etc. to the menu
        switch event.keyCode {
        case 49: togglePlay()                                   // space
        case 123: seek(by: shift ? -60 : -10)                   // ←
        case 124: seek(by: shift ? 60 : 10)                     // →
        case 126: changeVolume(by: 0.1)                         // ↑
        case 125: changeVolume(by: -0.1)                        // ↓
        case 115: jump(toFraction: 0)                           // home
        case 119: engine.seek(to: engine.duration); showOSD("End")   // end
        case 53:                                                // esc
            guard window?.styleMask.contains(.fullScreen) == true else { return false }
            toggleFullScreen()
        default:
            switch key {
            case "k": togglePlay()
            case "j": seek(by: -10)
            case "l": seek(by: 10)
            case "m": toggleMute()
            case "f": toggleFullScreen()
            case "s", "c": cycleSubtitles()
            case "q": NSApp.terminate(nil)
            case let d where d.count == 1 && ("0"..."9").contains(d):
                jump(toFraction: Double(Int(d)!) / 10)
            default: return false
            }
        }
        lastMouseMove = Date()
        return true
    }

    private func showOSD(_ text: String) {
        osdLayer.string = text
        let w = min(CGFloat(text.count) * 10 + 40, bounds.width - 20)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        osdLayer.frame = CGRect(x: 16, y: bounds.height - 50, width: w, height: 30)
        osdLayer.contentsScale = window?.backingScaleFactor ?? 2
        osdLayer.isHidden = false
        CATransaction.commit()
        osdUntil = Date().addingTimeInterval(1.5)
        lastMouseMove = Date()
    }

    // MARK: Periodic update

    private func tick() {
        let now = engine.currentTime
        if engine.isPlaying && engine.reachedEnd {
            engine.setPlaying(false)
        }
        playButton.image = NSImage(systemSymbolName: engine.isPlaying ? "pause.fill" : "play.fill",
                                   accessibilityDescription: nil)
        if timeline.duration < engine.duration { timeline.duration = engine.duration }
        timeline.position = now
        timeLabel.stringValue = "\(formatTime(timeline.displayedValue)) / \(formatTime(engine.duration))"

        let showControls = !engine.isPlaying || timeline.isScrubbing || Date().timeIntervalSince(lastMouseMove) < 2.5
        if controls.isHidden == showControls {
            controls.isHidden = !showControls
            if showControls { NSCursor.unhide() } else { NSCursor.setHiddenUntilMouseMoves(true) }
        }
        if Date() > osdUntil, !osdLayer.isHidden { osdLayer.isHidden = true }
        updateSubtitles(at: Int64(now * 1e9))
    }

    func updateSubtitles(at t: Int64) {
        guard let si = selectedSubtitle else {
            if !lastSubtitleKey.isEmpty { subtitleLayer.sublayers = nil; lastSubtitleKey = "" }
            return
        }
        let track = subtitleTracks[si]
        let active = track.active(at: t)
        let key = "\(si):\(active):\(bounds.size)"
        guard key != lastSubtitleKey else { return }
        lastSubtitleKey = key
        let scale = window?.backingScaleFactor ?? 2
        let sprites = SubtitleRenderer.sprites(track: track, indices: active, bounds: bounds, videoRect: videoRect, scale: scale)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        subtitleLayer.sublayers = sprites.map { s in
            let l = CALayer()
            l.contents = s.image
            l.frame = s.rect
            l.contentsGravity = .resize
            l.magnificationFilter = .linear
            return l
        }
        CATransaction.commit()
    }
}
