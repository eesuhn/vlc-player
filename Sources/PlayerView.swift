import AppKit
import AVFoundation

/// Video + subtitle overlay + auto-hiding control bar.
final class PlayerView: NSView {
    let engine: PlaybackEngine
    let subtitleTracks: [SubtitleTrack]
    private(set) var selectedSubtitle: Int?            // index into subtitleTracks
    /// Hosts the subtitle sprites in its own view so they stack below the controls deterministically.
    private let subtitleView = PassthroughView()
    private var subtitleLayer: CALayer { subtitleView.layer! }
    private var subtitleLift: CGFloat = 0
    private let feedback = FeedbackView()
    let controls = ControlBar()
    var timeline: TimelineView { controls.timeline }
    private let previewBubble = NSTextField(labelWithString: "")
    private var lastSubtitleKey = ""
    private var lastMouseMove = Date()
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
        subtitleView.wantsLayer = true
        addSubview(subtitleView)
        setupControls()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer!, forMode: .common)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    // A click that only activates the window must not toggle playback (the controls still accept it).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { false }

    private func setupControls() {
        addSubview(controls)
        controls.onPlayPause = { [weak self] in self?.togglePlay() }
        controls.onSkip = { [weak self] d in self?.seek(by: d) }
        controls.onMute = { [weak self] in self?.toggleMute() }
        controls.onVolume = { [weak self] v in self?.setVolume(v) }
        controls.onSubtitle = { [weak self] i in self?.selectSubtitle(i) }
        controls.onFullScreen = { [weak self] in self?.toggleFullScreen() }
        controls.setSubtitles(subtitleTracks.map(\.label), selected: selectedSubtitle)

        timeline.duration = max(engine.duration, 1)
        timeline.onSeek = { [weak self] t in
            self?.engine.seek(to: t)
            self?.lastMouseMove = Date()
        }
        timeline.onPreview = { [weak self] p in self?.showPreview(p) }

        previewBubble.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        previewBubble.textColor = .white
        previewBubble.alignment = .center
        previewBubble.wantsLayer = true
        previewBubble.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.75).cgColor
        previewBubble.layer?.cornerRadius = 5
        previewBubble.isHidden = true
        addSubview(previewBubble)
        addSubview(feedback)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        engine.videoLayer.frame = bounds
        subtitleView.frame = bounds
        CATransaction.commit()
        let w = min(bounds.width - 32, 760)
        controls.frame = NSRect(x: (bounds.width - w) / 2, y: 16, width: w, height: ControlBar.height)
        lastSubtitleKey = ""
        tick()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
        NotificationCenter.default.removeObserver(self)
        guard let window else { return }
        for name in [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(fullScreenChanged), name: name, object: window)
        }
    }

    @objc private func fullScreenChanged() {
        controls.setFullScreen(isFullScreen)
        revealControls()
    }

    var isFullScreen: Bool { window?.styleMask.contains(.fullScreen) == true }

    /// The title bar floats over the video (full-size content view), so it fades with the controls.
    private var titleBar: NSView? { window?.standardWindowButton(.closeButton)?.superview }

    override func mouseMoved(with event: NSEvent) { revealControls() }

    /// Shows the control bar and restarts its idle timer.
    func revealControls() {
        lastMouseMove = Date()
        tick()
    }

    private var pendingClick: DispatchWorkItem?

    /// Single click toggles playback, double click toggles full screen. The single-click action waits
    /// for the double-click interval so a double click doesn't also pause.
    override func mouseDown(with event: NSEvent) {
        pendingClick?.cancel()
        pendingClick = nil
        if event.clickCount >= 2 {
            if event.clickCount == 2 { toggleFullScreen() }
            return
        }
        let work = DispatchWorkItem { [weak self] in self?.togglePlay() }
        pendingClick = work
        DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval, execute: work)
    }

    /// Rect the picture occupies inside the view (aspect fit).
    var videoRect: CGRect {
        guard let v = engine.videoTrack, v.displayWidth > 0, v.displayHeight > 0 else { return bounds }
        return AVMakeRect(aspectRatio: CGSize(width: v.displayWidth, height: v.displayHeight), insideRect: bounds)
    }

    // MARK: Actions

    @objc func togglePlay() {
        engine.togglePause()
        showFeedback(engine.isPlaying ? "play.fill" : "pause.fill")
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

    func selectSubtitle(_ i: Int) {
        selectedSubtitle = (i >= 0 && i < subtitleTracks.count) ? i : nil
        controls.setSelectedSubtitle(selectedSubtitle)
        showFeedback(selectedSubtitle == nil ? "captions.bubble" : "captions.bubble.fill",
                     selectedSubtitle.map { subtitleTracks[$0].label } ?? "Subtitles Off")
        lastSubtitleKey = ""
    }

    func seek(by delta: Double) {
        let t = engine.currentTime + delta
        engine.seek(to: t)
        let amount = abs(delta) >= 60 ? 60 : 10
        showFeedback(delta > 0 ? "goforward.\(amount)" : "gobackward.\(amount)", formatTime(max(t, 0)))
    }

    func jump(toFraction f: Double) {
        let t = engine.duration * min(max(f, 0), 1)
        engine.seek(to: t)
        showFeedback("clock.arrow.circlepath", formatTime(t))
    }

    func changeVolume(by delta: Float) {
        engine.audioRenderer.isMuted = false
        engine.volume += delta
        showFeedback(ControlBar.volumeSymbol(engine.volume, muted: false), "\(Int((engine.volume * 100).rounded()))%")
    }

    func setVolume(_ v: Float) {
        engine.audioRenderer.isMuted = false
        engine.volume = v
    }

    @objc func toggleMute() {
        engine.audioRenderer.isMuted.toggle()
        let muted = engine.audioRenderer.isMuted
        showFeedback(ControlBar.volumeSymbol(engine.volume, muted: muted), muted ? "Muted" : "\(Int((engine.volume * 100).rounded()))%")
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
        case 119: engine.seek(to: engine.duration); showFeedback("forward.end.fill", "End")   // end
        case 53:                                                // esc
            guard isFullScreen else { return false }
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

    private func showFeedback(_ symbol: String, _ text: String? = nil) {
        feedback.show(symbol: symbol, text: text, in: videoRect.intersection(bounds))
    }

    // MARK: Periodic update

    private func tick() {
        let now = engine.currentTime
        if engine.isPlaying && engine.reachedEnd {
            engine.setPlaying(false)
        }
        controls.update(time: now, duration: engine.duration, playing: engine.isPlaying,
                        volume: engine.volume, muted: engine.audioRenderer.isMuted)

        let mouse = convert(window?.mouseLocationOutsideOfEventStream ?? .zero, from: nil)
        let pointerOnBar = !controls.isHidden && controls.frame.contains(mouse)
        setControlsVisible(!engine.isPlaying || timeline.isScrubbing || pointerOnBar
                           || Date().timeIntervalSince(lastMouseMove) < 2.5)
        updateSubtitles(at: Int64(now * 1e9))
        updateSubtitleLift()
    }

    private var controlsVisible = true

    /// Fades the control bar in or out; the cursor hides along with it while it is over the video.
    private func setControlsVisible(_ visible: Bool) {
        guard visible != controlsVisible else { return }
        controlsVisible = visible
        if visible { controls.isHidden = false }        // hidden views also stop taking clicks
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.25
            controls.animator().alphaValue = visible ? 1 : 0
            if !isFullScreen { titleBar?.animator().alphaValue = visible ? 1 : 0 }
        }, completionHandler: { [weak self] in
            guard let self, !self.controlsVisible else { return }
            self.controls.isHidden = true
        })
        if visible {
            NSCursor.unhide()
        } else {
            previewBubble.isHidden = true
            if bounds.contains(convert(window?.mouseLocationOutsideOfEventStream ?? .zero, from: nil)) {
                NSCursor.setHiddenUntilMouseMoves(true)
            }
        }
    }

    /// Moves the subtitles up while the control bar is visible, so the bar never covers them.
    private func updateSubtitleLift() {
        var lift: CGFloat = 0
        if controlsVisible, let lowest = subtitleLayer.sublayers?.map(\.frame.minY).min() {
            lift = max(0, controls.frame.maxY + 10 - lowest)
        }
        guard lift != subtitleLift else { return }
        subtitleLift = lift
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.25)
        subtitleLayer.sublayerTransform = CATransform3DMakeTranslation(0, lift, 0)
        CATransaction.commit()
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

/// Layer host that never takes mouse events.
final class PassthroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
