import AppKit
import AVFoundation
import CoreImage
import UniformTypeIdentifiers
import VideoToolbox

let usage = """
usage: vlc-player <file.mkv> [options]
       vlc-player --pick DIR [--state FILE]
  (no options)               open the player window
  --sub N                    start with subtitle track N (MKV track number), 0 = off
  --start SEC                start playing at SEC seconds
  --state FILE               remember position and subtitle track per movie in FILE (JSON)
  --pick DIR                 choose a movie in DIR from a terminal menu; prints its path and start time
  --info                     print the tracks and exit
  --snapshot SEC OUT.png     decode the frame at SEC seconds, burn in subtitles, save PNG, exit
  --autotest OUT.png         play, seek, drive hotkeys/timeline/full screen, save frame + UI, quit

keys: space play/pause · ←/→ ±10s (shift ±60s) · ↑/↓ volume · m mute · s cycle subtitles · f fullscreen · q quit
"""

var args = Array(CommandLine.arguments.dropFirst())
func option(_ name: String, count: Int = 1) -> [String]? {
    guard let i = args.firstIndex(of: name), i + count < args.count else { return nil }
    return Array(args[(i + 1)...(i + count)])
}
let history = option("--state").map { WatchHistory(path: $0[0]) }

if let pick = option("--pick") {
    exit(Picker.run(dir: pick[0], history: history))
}
guard let path = args.first, !path.hasPrefix("-") else {
    print(usage)
    exit(1)
}

let file: MKVFile
do {
    file = try MKVFile(path: path)
} catch {
    log("error: \(error)")
    exit(1)
}

let subTracks = file.tracks.filter(SubtitleTrack.isSupported).map(SubtitleTrack.init)
let requestedSub: Int?? = option("--sub").flatMap { Int($0[0]) }.map { n in
    n == 0 ? nil : subTracks.firstIndex { $0.info.number == n }
}

// MARK: --info

if args.contains("--info") {
    print("file: \(path)")
    print(String(format: "duration: %@ (%.3fs)  title: %@", formatTime(file.duration), file.duration, file.title))
    for t in file.tracks {
        var line = "  track \(t.label)  type=\(t.type)"
        if t.type == MKVTrack.typeVideo { line += "  \(t.pixelWidth)x\(t.pixelHeight) supported=\(makeVideoFormat(t) != nil)" }
        if t.type == MKVTrack.typeAudio { line += "  \(Int(t.sampleRate))Hz \(t.channels)ch supported=\(makeAudioFormat(t) != nil)" }
        if t.type == MKVTrack.typeSubtitle { line += "  supported=\(SubtitleTrack.isSupported(t))" }
        if t.zlibCompressed { line += "  zlib" }
        print(line + (t.isDefault ? "  [default]" : ""))
    }
    print("cue points: \(file.cues.count)")
    exit(0)
}

// MARK: Frame compositing helpers (used by --snapshot and --autotest)

func cgImage(from pb: CVPixelBuffer) -> CGImage? {
    let ci = CIImage(cvPixelBuffer: pb)
    return CIContext().createCGImage(ci, from: ci.extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
}

func compose(frame: CGImage, track: SubtitleTrack?, at ns: Int64) -> CGImage? {
    let w = frame.width, h = frame.height
    guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    let rect = CGRect(x: 0, y: 0, width: w, height: h)
    ctx.draw(frame, in: rect)
    if let t = track {
        for s in SubtitleRenderer.sprites(track: t, indices: t.active(at: ns), bounds: rect, videoRect: rect, scale: 1) {
            ctx.draw(s.image, in: s.rect)
        }
    }
    return ctx.makeImage()
}

func savePNG(_ img: CGImage, to out: String) -> Bool {
    guard let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: out) as CFURL,
                                                     UTType.png.identifier as CFString, 1, nil) else { return false }
    CGImageDestinationAddImage(dest, img, nil)
    return CGImageDestinationFinalize(dest)
}

/// Saves what the window shows: the view hierarchy (controls, subtitles) over the displayed video frame,
/// which `cacheDisplay` cannot capture from the sample-buffer layer itself.
@available(macOS 14.4, *)
func captureWindow(_ v: PlayerView, engine e: PlaybackEngine, to out: String) -> Bool {
    guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return false }
    v.layer?.backgroundColor = .clear
    e.videoLayer.backgroundColor = .clear
    v.cacheDisplay(in: v.bounds, to: rep)
    v.layer?.backgroundColor = .black
    e.videoLayer.backgroundColor = .black
    guard let ui = rep.cgImage, let pb = e.videoRenderer.displayedPixelBuffer(), let frame = cgImage(from: pb),
          let ctx = CGContext(data: nil, width: ui.width, height: ui.height, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
    let all = CGRect(x: 0, y: 0, width: ui.width, height: ui.height)
    let s = CGFloat(ui.width) / v.bounds.width, vr = v.videoRect
    ctx.setFillColor(.black)
    ctx.fill(all)
    ctx.draw(frame, in: CGRect(x: vr.minX * s, y: vr.minY * s, width: vr.width * s, height: vr.height * s))
    ctx.draw(ui, in: all)
    return ctx.makeImage().map { savePNG($0, to: out) } ?? false
}

func defaultSubtitleIndex() -> Int? {
    if let r = requestedSub { return r }
    return subTracks.firstIndex { $0.info.isDefault || $0.info.isForced } ?? (subTracks.isEmpty ? nil : 0)
}

// MARK: --snapshot

if let snap = option("--snapshot", count: 2), let seconds = Double(snap[0]) {
    let out = snap[1]
    let target = Int64(seconds * 1e9)
    guard let vt = file.tracks.first(where: { $0.type == MKVTrack.typeVideo }), let fmt = makeVideoFormat(vt) else {
        log("no supported video track"); exit(1)
    }
    var session: VTDecompressionSession?
    let attrs = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA] as CFDictionary
    let vtStatus = VTDecompressionSessionCreate(allocator: nil, formatDescription: fmt, decoderSpecification: nil,
                                                imageBufferAttributes: attrs, outputCallback: nil,
                                                decompressionSessionOut: &session)
    if vtStatus != noErr { log("VTDecompressionSessionCreate status \(vtStatus)") }
    guard vtStatus == noErr, let vs = session else {
        log("VideoToolbox could not create a decoder for \(vt.codecID) (HEVC hw supported: \(VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)))"); exit(1)
    }
    let reader = MKVReader(file: file, tracks: [vt.number])
    let keyTime = reader.seek(to: target, track: vt.number)
    var best: (pts: Int64, pb: CVPixelBuffer)?
    var decoded = 0, errors = 0
    var started = false
    var afterTarget = 0
    while let p = reader.next() {
        if !started { guard p.keyframe else { continue }; started = true }
        guard let sb = makeVideoSample(p, format: fmt, frameDuration: vt.defaultDuration) else { continue }
        VTDecompressionSessionDecodeFrame(vs, sampleBuffer: sb, flags: [], infoFlagsOut: nil) { status, _, image, pts, _ in
            guard status == noErr, let pb = image else { errors += 1; return }
            decoded += 1
            let ns = Int64(CMTimeGetSeconds(pts) * 1e9)
            if ns <= target, best == nil || ns > best!.pts { best = (ns, pb) }
        }
        if p.pts > target { afterTarget += 1 }
        if afterTarget > 8 { break }            // enough to cover B-frame reordering
    }
    VTDecompressionSessionWaitForAsynchronousFrames(vs)
    log("decoded \(decoded) frames from keyframe at \(formatTime(Double(keyTime) / 1e9)) (\(errors) errors)")
    guard let frame = best, let img = cgImage(from: frame.pb) else { log("no frame decoded"); exit(1) }

    let subIdx = defaultSubtitleIndex()
    if let si = subIdx {
        let t = subTracks[si]
        SubtitleScanner.scan(file: file, tracks: [t], until: target + 60_000_000_000) { text, pgs in
            t.append(text: text[t.info.number] ?? [], pgs: pgs[t.info.number] ?? [])
        }
        let active = t.active(at: frame.pts)
        log("subtitle \(t.label): \(active.isEmpty ? "nothing on screen" : "showing cue(s) \(active)")")
        for i in active where !t.isBitmap { log("  text: \(t.textCues[i].text.replacingOccurrences(of: "\n", with: " / "))") }
        for i in active where t.isBitmap {
            let d = t.pgs[i]
            log("  pgs canvas \(d.canvasWidth)x\(d.canvasHeight): " + d.objects.map { "\($0.width)x\($0.height)@\($0.x),\($0.y)" }.joined(separator: " "))
        }
    }
    guard let final = compose(frame: img, track: subIdx.map { subTracks[$0] }, at: frame.pts), savePNG(final, to: out) else {
        log("could not write \(out)"); exit(1)
    }
    log("wrote \(out) (\(img.width)x\(img.height), frame pts \(String(format: "%.3f", Double(frame.pts) / 1e9))s)")
    exit(0)
}

// MARK: GUI

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate(file: file, history: history, startAt: option("--start").flatMap { Double($0[0]) } ?? 0)
app.delegate = delegate

if let auto = option("--autotest") {
    let out = auto[0]
    let uiOut = (out as NSString).deletingPathExtension + "-ui.png"
    delegate.onLaunch = { d in
        if let r = requestedSub { d.playerView.selectSubtitle(r ?? -1) }
        let e = d.engine!
        let v = d.playerView!
        func status() -> String {
            let vs = e.videoRenderer.status == .failed ? "FAILED \(e.videoRenderer.error?.localizedDescription ?? "")" : "\(e.videoRenderer.status.rawValue)"
            let a = e.audioRenderer.status == .failed ? "FAILED \(e.audioRenderer.error?.localizedDescription ?? "")" : "\(e.audioRenderer.status.rawValue)"
            return String(format: "clock=%.3fs rate=%.1f video=%@ audio=%@", e.currentTime, e.synchronizer.rate, vs, a)
        }
        var failed = false
        func check(_ ok: Bool, _ what: String) {
            log("check: \(ok ? "ok  " : "FAIL") \(what)")
            if !ok { failed = true }
        }
        // Synthetic input goes through NSApp's event queue, i.e. the same path as real input.
        func postKey(_ code: UInt16, _ chars: String) {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                NSApp.postEvent(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [],
                                                 timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: d.window.windowNumber, context: nil, characters: chars,
                                                 charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)!,
                                atStart: false)
            }
        }
        func postClick(at p: NSPoint) {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                NSApp.postEvent(NSEvent.mouseEvent(with: type, location: p, modifierFlags: [],
                                                   timestamp: ProcessInfo.processInfo.systemUptime,
                                                   windowNumber: d.window.windowNumber, context: nil, eventNumber: 0,
                                                   clickCount: 1, pressure: 1)!, atStart: false)
            }
        }

        // Steps run one after another; each waits `delay` seconds after the previous one.
        var steps = [(delay: Double, run: () -> Void)]()
        func step(_ delay: Double, _ run: @escaping () -> Void) { steps.append((delay, run)) }
        func runStep(_ i: Int) {
            guard i < steps.count else {
                log(failed ? "AUTOTEST FAILED" : "AUTOTEST PASSED")
                exit(failed ? 1 : 0)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + steps[i].delay) { steps[i].run(); runStep(i + 1) }
        }

        var mark = 0.0
        step(1) {
            log("t+1s   " + status())
            mark = e.currentTime
            if d.startAt > 0 {
                check(mark >= d.startAt && mark < d.startAt + 3, String(format: "--start %.0f → clock at %.2fs", d.startAt, mark))
            }
        }
        step(3) {
            log("t+4s   " + status())
            check(abs(e.currentTime - mark - 3) < 0.5, String(format: "clock advanced %.2fs over 3s of wall time", e.currentTime - mark))
            e.seek(to: 1200)
        }
        step(4) {
            log("t+8s   " + status())
            let ct = e.currentTime
            check(ct > 1201 && ct < 1206, String(format: "seek to 20:00 → clock at %.2fs", ct))
            check(e.videoRenderer.status != .failed && e.audioRenderer.status != .failed, "renderers healthy")
            if #available(macOS 14.4, *) {
                let sub = v.selectedSubtitle.map { d.subtitleTracks[$0] }
                let ns = Int64(ct * 1e9)
                if let s = sub { log("subtitle cues active at \(formatTime(ct)): \(s.active(at: ns))") }
                let img = e.videoRenderer.displayedPixelBuffer().flatMap(cgImage(from:))
                let saved = img.flatMap { compose(frame: $0, track: sub, at: ns) }.map { savePNG($0, to: out) } ?? false
                check(saved, "displayed frame saved to \(out)")
            }
            mark = e.currentTime
            postKey(124, String(UnicodeScalar(NSRightArrowFunctionKey)!))
        }
        step(1) {
            let jumped = e.currentTime - mark
            check(jumped > 10.3 && jumped < 12, String(format: "→ key skipped forward %.2fs", jumped))
            postKey(49, " ")
        }
        step(0.6) {
            check(!e.isPlaying, "space paused playback")
            postKey(49, " ")
        }
        step(0.6) {
            check(e.isPlaying, "space resumed playback")
            v.revealControls()
        }
        step(0.4) {
            let tl = v.timeline
            postClick(at: tl.convert(NSPoint(x: tl.bounds.midX, y: tl.bounds.midY), to: nil))
        }
        step(1.5) {
            let half = e.duration / 2
            check(abs(e.currentTime - half) < 5,
                  String(format: "timeline click at 50%% → clock %.1fs (target %.1fs)", e.currentTime, half))
            if #available(macOS 14.4, *) { check(captureWindow(v, engine: e, to: uiOut), "window UI saved to \(uiOut)") }
        }
        // ←/→ bursts at several speeds; at 10 ms each seek lands while the previous one is in flight.
        func frameDigest() -> Int? {
            guard #available(macOS 14.4, *), let pb = e.videoRenderer.displayedPixelBuffer(),
                  let data = cgImage(from: pb)?.dataProvider?.data else { return nil }
            return (data as Data).hashValue
        }
        var digest: Int?
        var burstStart = Date()
        for (gap, keys) in [(0.01, String(repeating: "rrlrlrrrlr", count: 6) + "l"), (0.15, "rrrrrlllllrrrrlllll"), (0.3, "rlrrlrl")] {
            for (i, k) in keys.enumerated() {
                step(i == 0 ? 0 : gap) {
                    if i == 0 { mark = e.currentTime; burstStart = Date() }
                    if k == "r" { postKey(124, String(UnicodeScalar(NSRightArrowFunctionKey)!)) }
                    else { postKey(123, String(UnicodeScalar(NSLeftArrowFunctionKey)!)) }
                }
            }
            step(2) {
                let net = keys.filter { $0 == "r" }.count - keys.filter { $0 == "l" }.count
                // Playback runs between the keys but holds while each seek lands, so the clock is somewhere
                // between the summed jumps and that plus the wall time; a lost or doubled key is 10 s off.
                let low = mark + Double(net * 10), high = low + Date().timeIntervalSince(burstStart) + 0.5
                check(e.currentTime > low - 0.5 && e.currentTime < high,
                      String(format: "←/→ every %.2fs → clock %.1fs (expected %.1f–%.1fs)", gap, e.currentTime, low, high))
                digest = frameDigest()
            }
            step(1) {
                let now = frameDigest()
                check(digest != nil && now != nil && digest != now, "video still advancing after ←/→ every \(gap)s")
            }
        }
        step(0) {
            v.toggleFullScreen()
        }
        step(2) {
            check(v.isFullScreen, "entered full screen")
            v.toggleFullScreen()
        }
        step(2) { check(!v.isFullScreen, "left full screen") }
        if let h = d.history {
            step(0) {
                v.cycleSubtitles()                                      // saves via onSubtitleChange
                let saved = h.entry(for: d.file.path)
                let sub = v.selectedSubtitle.map { d.subtitleTracks[$0].info.number } ?? 0
                check(saved?.subtitle == sub, "subtitle choice saved (track \(sub), got \(saved?.subtitle.map(String.init) ?? "nil"))")
                check(saved?.position.map { abs($0 - e.currentTime) < 1 } == true,
                      String(format: "position saved (clock %.1fs, got %@)", e.currentTime, saved?.position.map { String(format: "%.1fs", $0) } ?? "nil"))
            }
        }
        runStep(0)
    }
} else if let r = requestedSub {
    delegate.onLaunch = { d in d.playerView.selectSubtitle(r ?? -1) }
}

app.run()
