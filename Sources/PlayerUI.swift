import AppKit
import AVFoundation

func formatTime(_ s: Double) -> String {
    let t = Int(max(0, s))
    return String(format: "%d:%02d:%02d", t / 3600, (t / 60) % 60, t % 60)
}

/// Video + subtitle overlay + auto-hiding control bar.
final class PlayerView: NSView {
    let engine: PlaybackEngine
    let subtitleTracks: [SubtitleTrack]
    private(set) var selectedSubtitle: Int?            // index into subtitleTracks
    private let subtitleLayer = CALayer()
    private let osdLayer = CATextLayer()
    private let controls = NSVisualEffectView()
    private let playButton = NSButton()
    private let slider = NSSlider()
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

        slider.minValue = 0
        slider.maxValue = max(engine.duration, 1)
        slider.isContinuous = false
        slider.target = self
        slider.action = #selector(sliderMoved)
        controls.addSubview(slider)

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
        slider.frame = NSRect(x: 44, y: 10, width: max(20, timeLabel.frame.minX - 52), height: 20)
        lastSubtitleKey = ""
        tick()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseMoved(with event: NSEvent) { lastMouseMove = Date() }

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

    @objc private func sliderMoved() {
        engine.seek(to: slider.doubleValue)
        showOSD(formatTime(slider.doubleValue))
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

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 49: togglePlay()                                   // space
        case 123: seek(by: event.modifierFlags.contains(.shift) ? -60 : -10)   // left
        case 124: seek(by: event.modifierFlags.contains(.shift) ? 60 : 10)     // right
        case 126: engine.volume += 0.1; showOSD("Volume \(Int(engine.volume * 100))%")   // up
        case 125: engine.volume -= 0.1; showOSD("Volume \(Int(engine.volume * 100))%")   // down
        case 53: if window?.styleMask.contains(.fullScreen) == true { window?.toggleFullScreen(nil) }  // esc
        default:
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "s":
                let n = subtitleTracks.count
                let next = (selectedSubtitle ?? -1) + 1
                selectSubtitle(next >= n ? -1 : next)
            case "f": window?.toggleFullScreen(nil)
            case "m":
                engine.audioRenderer.isMuted.toggle()
                showOSD(engine.audioRenderer.isMuted ? "Muted" : "Unmuted")
            case "q": NSApp.terminate(nil)
            default: super.keyDown(with: event)
            }
        }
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
        if slider.maxValue < engine.duration { slider.maxValue = engine.duration }
        if NSEvent.pressedMouseButtons == 0 || !controls.frame.contains(convert(window?.mouseLocationOutsideOfEventStream ?? .zero, from: nil)) {
            slider.doubleValue = now
        }
        timeLabel.stringValue = "\(formatTime(now)) / \(formatTime(engine.duration))"

        let showControls = !engine.isPlaying || Date().timeIntervalSince(lastMouseMove) < 2.5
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

final class AppDelegate: NSObject, NSApplicationDelegate {
    let file: MKVFile
    var window: NSWindow!
    var playerView: PlayerView!
    var engine: PlaybackEngine!
    var subtitleTracks = [SubtitleTrack]()
    var onLaunch: ((AppDelegate) -> Void)?

    init(file: MKVFile) { self.file = file }

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMenu()
        engine = PlaybackEngine(file: file)
        subtitleTracks = file.tracks.filter(SubtitleTrack.isSupported).map(SubtitleTrack.init)
        let initial = subtitleTracks.firstIndex { $0.info.isDefault || $0.info.isForced } ?? (subtitleTracks.isEmpty ? nil : 0)
        startSubtitleScan()

        var size = NSSize(width: 1280, height: 720)
        if let v = engine.videoTrack, v.displayWidth > 0 {
            size.height = (size.width * CGFloat(v.displayHeight) / CGFloat(v.displayWidth)).rounded()
        }
        window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = file.title.isEmpty ? (file.path as NSString).lastPathComponent : file.title
        window.collectionBehavior = [.fullScreenPrimary]
        window.backgroundColor = .black
        window.contentAspectRatio = size
        playerView = PlayerView(engine: engine, subtitles: subtitleTracks, initialSubtitle: initial)
        window.contentView = playerView
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(playerView)
        NSApp.activate(ignoringOtherApps: true)
        engine.start()
        onLaunch?(self)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    private func startSubtitleScan() {
        let tracks = subtitleTracks
        guard !tracks.isEmpty else { return }
        let file = self.file
        Thread.detachNewThread {
            let started = Date()
            SubtitleScanner.scan(file: file, tracks: tracks) { text, pgs in
                DispatchQueue.main.async {
                    for t in tracks {
                        t.append(text: text[t.info.number] ?? [], pgs: pgs[t.info.number] ?? [])
                    }
                }
            }
            DispatchQueue.main.async {
                let counts = tracks.map { "\($0.label): \($0.isBitmap ? $0.pgs.count : $0.textCues.count)" }
                log("subtitle scan finished in \(String(format: "%.1f", Date().timeIntervalSince(started)))s — \(counts.joined(separator: ", "))")
            }
        }
    }

    private func setupMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit MKV Player", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        NSApp.mainMenu = main
    }
}

func log(_ s: String) {
    FileHandle.standardError.write((s + "\n").data(using: .utf8)!)
}
