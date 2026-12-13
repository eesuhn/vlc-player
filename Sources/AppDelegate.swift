import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    let file: MKVFile
    let history: WatchHistory?
    let startAt: Double
    var window: NSWindow!
    var playerView: PlayerView!
    var engine: PlaybackEngine!
    var subtitleTracks = [SubtitleTrack]()
    var onLaunch: ((AppDelegate) -> Void)?
    private var keyMonitor: Any?
    private var subtitlesMenu: NSMenu?
    private var saveTimer: Timer?

    init(file: MKVFile, history: WatchHistory? = nil, startAt: Double = 0) {
        self.file = file
        self.history = history
        self.startAt = startAt
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMenu()
        engine = PlaybackEngine(file: file)
        subtitleTracks = file.tracks.filter(SubtitleTrack.isSupported).map(SubtitleTrack.init)
        let initial = savedSubtitle()
            ?? subtitleTracks.firstIndex { $0.info.isDefault || $0.info.isForced } ?? (subtitleTracks.isEmpty ? nil : 0)
        startSubtitleScan()

        var size = NSSize(width: 1280, height: 720)
        if let v = engine.videoTrack, v.displayWidth > 0 {
            size.height = (size.width * CGFloat(v.displayHeight) / CGFloat(v.displayWidth)).rounded()
        }
        window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        window.title = file.title.isEmpty ? (file.path as NSString).lastPathComponent : file.title
        window.collectionBehavior = [.fullScreenPrimary]
        window.titlebarAppearsTransparent = true
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = .black
        window.contentAspectRatio = size
        playerView = PlayerView(engine: engine, subtitles: subtitleTracks, initialSubtitle: initial)
        window.contentView = playerView
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(playerView)
        NSApp.activate(ignoringOtherApps: true)
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            return self.playerView.handleKey(event) ? nil : event
        }
        engine.start(at: startAt)
        if history != nil {
            playerView.onSubtitleChange = { [weak self] in self?.saveHistory() }
            saveTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.saveHistory() }
        }
        onLaunch?(self)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    // Also runs after the window is closed, since the app then terminates.
    func applicationWillTerminate(_ notification: Notification) { saveHistory() }

    // MARK: Watch history

    /// Subtitle track remembered for this movie: `.some(nil)` = off, nil = nothing usable saved.
    private func savedSubtitle() -> Int?? {
        guard let n = history?.entry(for: file.path)?.subtitle else { return nil }
        if n == 0 { return .some(nil) }
        return subtitleTracks.firstIndex { $0.info.number == n }.map { .some($0) }
    }

    func saveHistory() {
        guard let history, let engine, let playerView else { return }
        let position = engine.reachedEnd ? nil : WatchHistory.resumePosition(engine.currentTime, duration: engine.duration)
        let subtitle = playerView.selectedSubtitle.map { subtitleTracks[$0].info.number } ?? 0
        history.update(file.path) { e in
            e.position = position
            e.subtitle = subtitle
        }
    }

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

    // MARK: Menus

    private func setupMenu() {
        let main = NSMenu()
        func submenu(_ title: String) -> NSMenu {
            let item = NSMenuItem()
            let menu = NSMenu(title: title)
            item.submenu = menu
            main.addItem(item)
            return menu
        }
        // Keys are handled by the key monitor first; the equivalents here are for discoverability.
        func add(_ menu: NSMenu, _ title: String, _ action: Selector, _ key: String,
                 _ mods: NSEvent.ModifierFlags = []) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = mods
            item.target = self
            menu.addItem(item)
        }
        let arrowLeft = String(Character(UnicodeScalar(NSLeftArrowFunctionKey)!))
        let arrowRight = String(Character(UnicodeScalar(NSRightArrowFunctionKey)!))
        let arrowUp = String(Character(UnicodeScalar(NSUpArrowFunctionKey)!))
        let arrowDown = String(Character(UnicodeScalar(NSDownArrowFunctionKey)!))

        let app = submenu("vlc-player")
        app.addItem(withTitle: "Quit vlc-player", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let playback = submenu("Playback")
        add(playback, "Play/Pause", #selector(menuPlayPause), " ")
        playback.addItem(.separator())
        add(playback, "Skip Back 10 s", #selector(menuSkipBack), arrowLeft)
        add(playback, "Skip Forward 10 s", #selector(menuSkipForward), arrowRight)
        add(playback, "Skip Back 1 min", #selector(menuSkipBackLong), arrowLeft, .shift)
        add(playback, "Skip Forward 1 min", #selector(menuSkipForwardLong), arrowRight, .shift)
        playback.addItem(.separator())
        add(playback, "Volume Up", #selector(menuVolumeUp), arrowUp)
        add(playback, "Volume Down", #selector(menuVolumeDown), arrowDown)
        add(playback, "Mute", #selector(menuMute), "m")

        let subs = submenu("Subtitles")
        subs.delegate = self
        subtitlesMenu = subs

        let view = submenu("View")
        let fs = NSMenuItem(title: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fs.keyEquivalentModifierMask = [.control, .command]
        view.addItem(fs)

        NSApp.mainMenu = main
    }

    @objc private func menuPlayPause() { playerView.togglePlay() }
    @objc private func menuSkipBack() { playerView.seek(by: -10) }
    @objc private func menuSkipForward() { playerView.seek(by: 10) }
    @objc private func menuSkipBackLong() { playerView.seek(by: -60) }
    @objc private func menuSkipForwardLong() { playerView.seek(by: 60) }
    @objc private func menuVolumeUp() { playerView.changeVolume(by: 0.1) }
    @objc private func menuVolumeDown() { playerView.changeVolume(by: -0.1) }
    @objc private func menuMute() { playerView.toggleMute() }
    @objc private func menuSelectSubtitle(_ sender: NSMenuItem) { playerView.selectSubtitle(sender.tag) }
}

extension AppDelegate: NSMenuDelegate {
    /// Rebuilds the Subtitles menu each time it opens so the checkmark follows the current track.
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === subtitlesMenu else { return }
        menu.removeAllItems()
        ControlBar.subtitleMenuItems(labels: subtitleTracks.map(\.label), selected: playerView?.selectedSubtitle,
                                     target: self, action: #selector(menuSelectSubtitle(_:))).forEach(menu.addItem)
        menu.addItem(.separator())
        let cycle = NSMenuItem(title: "Next Subtitle Track", action: #selector(menuCycleSubtitles), keyEquivalent: "s")
        cycle.keyEquivalentModifierMask = []
        cycle.target = self
        menu.addItem(cycle)
    }

    @objc private func menuCycleSubtitles() { playerView.cycleSubtitles() }
}
