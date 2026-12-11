import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    let file: MKVFile
    var window: NSWindow!
    var playerView: PlayerView!
    var engine: PlaybackEngine!
    var subtitleTracks = [SubtitleTrack]()
    var onLaunch: ((AppDelegate) -> Void)?
    private var keyMonitor: Any?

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
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            return self.playerView.handleKey(event) ? nil : event
        }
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
