import AppKit
import AVFoundation
import CoreImage
import UniformTypeIdentifiers
import VideoToolbox

let usage = """
usage: mkvplayer <file.mkv> [options]
  (no options)               open the player window
  --sub N                    start with subtitle track N (MKV track number), 0 = off
  --info                     print the tracks and exit
  --snapshot SEC OUT.png     decode the frame at SEC seconds, burn in subtitles, save PNG, exit
  --autotest OUT.png         play, seek, verify A/V clocks, save the displayed frame, quit

keys: space play/pause · ←/→ ±10s (shift ±60s) · ↑/↓ volume · m mute · s cycle subtitles · f fullscreen · q quit
"""

var args = Array(CommandLine.arguments.dropFirst())
guard let path = args.first, !path.hasPrefix("-") else {
    print(usage)
    exit(1)
}
func option(_ name: String, count: Int = 1) -> [String]? {
    guard let i = args.firstIndex(of: name), i + count < args.count else { return nil }
    return Array(args[(i + 1)...(i + count)])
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
        guard let sb = makeVideoSample(p, format: fmt, frameDuration: vt.defaultDuration, hidden: false) else { continue }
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
let delegate = AppDelegate(file: file)
app.delegate = delegate

if let auto = option("--autotest") {
    let out = auto[0]
    delegate.onLaunch = { d in
        if let r = requestedSub { d.playerView.selectSubtitle(r ?? -1) }
        let e = d.engine!
        func status() -> String {
            let v = e.videoRenderer.status == .failed ? "FAILED \(e.videoRenderer.error?.localizedDescription ?? "")" : "\(e.videoRenderer.status.rawValue)"
            let a = e.audioRenderer.status == .failed ? "FAILED \(e.audioRenderer.error?.localizedDescription ?? "")" : "\(e.audioRenderer.status.rawValue)"
            return String(format: "clock=%.3fs rate=%.1f video=%@ audio=%@", e.currentTime, e.synchronizer.rate, v, a)
        }
        var checks = [String]()
        var failed = false
        func at(_ delay: Double, _ block: @escaping () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: block)
        }
        var t1 = 0.0
        at(1) { log("t+1s   " + status()); t1 = e.currentTime }
        at(4) {
            log("t+4s   " + status())
            let advanced = e.currentTime - t1
            checks.append(String(format: "clock advanced %.2fs over 3s of wall time", advanced))
            if advanced < 2.5 || advanced > 3.5 { failed = true }
            e.seek(to: 1200)
            log("seek → 20:00")
        }
        at(8) {
            log("t+8s   " + status())
            let ct = e.currentTime
            checks.append(String(format: "after seek clock at %.2fs", ct))
            if ct < 1201 || ct > 1206 { failed = true }
            if e.videoRenderer.status == .failed || e.audioRenderer.status == .failed { failed = true }
            guard #available(macOS 14.4, *) else {
                checks.forEach { log("check: " + $0) }
                log(failed ? "AUTOTEST FAILED" : "AUTOTEST PASSED (frame capture needs macOS 14.4)")
                exit(failed ? 1 : 0)
            }
            if let pb = e.videoRenderer.displayedPixelBuffer(), let img = cgImage(from: pb) {
                let sub = d.playerView.selectedSubtitle.map { d.subtitleTracks[$0] }
                let ns = Int64(ct * 1e9)
                if let s = sub { log("subtitle cues active at \(formatTime(ct)): \(s.active(at: ns))") }
                if let final = compose(frame: img, track: sub, at: ns), savePNG(final, to: out) {
                    checks.append("displayed frame \(img.width)x\(img.height) saved to \(out)")
                }
            } else {
                checks.append("no displayed pixel buffer")
                failed = true
            }
            checks.forEach { log("check: " + $0) }
            log(failed ? "AUTOTEST FAILED" : "AUTOTEST PASSED")
            exit(failed ? 1 : 0)
        }
    }
} else if let r = requestedSub {
    delegate.onLaunch = { d in d.playerView.selectSubtitle(r ?? -1) }
}

app.run()
