import AppKit

struct TextCue {
    let start: Int64
    let end: Int64
    let text: String        // lightweight markup: <i>, <b> kept, everything else stripped
}

/// All cues of one subtitle track, filled progressively by the background scan.
final class SubtitleTrack {
    let info: MKVTrack
    let isBitmap: Bool
    private(set) var textCues = [TextCue]()
    private(set) var pgs = [PGSDisplay]()

    init(info: MKVTrack) {
        self.info = info
        self.isBitmap = info.codecID == "S_HDMV/PGS"
    }

    static func isSupported(_ t: MKVTrack) -> Bool {
        t.type == MKVTrack.typeSubtitle &&
            ["S_HDMV/PGS", "S_TEXT/UTF8", "S_TEXT/ASS", "S_TEXT/SSA", "S_TEXT/WEBVTT", "S_SSA", "S_ASS"].contains(t.codecID)
    }

    var label: String {
        let kind = isBitmap ? "PGS" : "Text"
        let name = info.name.isEmpty ? "" : " – \(info.name)"
        return "\(info.language.uppercased()) \(kind)\(name) (#\(info.number))"
    }

    func append(text: [TextCue], pgs newPGS: [PGSDisplay]) {
        textCues.append(contentsOf: text)
        pgs.append(contentsOf: newPGS)
    }

    private var count: Int { isBitmap ? pgs.count : textCues.count }
    private func start(_ i: Int) -> Int64 { isBitmap ? pgs[i].start : textCues[i].start }
    private func end(_ i: Int) -> Int64 { isBitmap ? pgs[i].end : textCues[i].end }

    /// Indices of the cues visible at time `t` (ns), oldest first.
    func active(at t: Int64) -> [Int] {
        var lo = 0, hi = count
        while lo < hi {                       // first cue with start > t
            let mid = (lo + hi) / 2
            if start(mid) <= t { lo = mid + 1 } else { hi = mid }
        }
        var out = [Int]()
        var i = lo - 1
        while i >= 0 && i >= lo - 8 {         // a few earlier cues may still overlap
            if end(i) > t { out.append(i) }
            i -= 1
        }
        return out.reversed()
    }
}

// MARK: - Scanning

enum SubtitleScanner {
    /// Reads every subtitle block of `tracks` and reports cues in batches. Tracks the Cues index points into
    /// block by block (mkvmerge indexes every subtitle block) are read straight from those blocks; the rest
    /// need a walk over all clusters, which pages in the whole file (4+ GB, seconds on a cold start).
    static func scan(file: MKVFile, tracks: [SubtitleTrack], until limit: Int64 = .max,
                     batch: (_ text: [Int: [TextCue]], _ pgs: [Int: [PGSDisplay]]) -> Void) {
        let byNumber = Dictionary(uniqueKeysWithValues: tracks.map { ($0.info.number, $0) })
        var parsers = [Int: PGSParser]()
        var text = [Int: [TextCue]]()
        var pgs = [Int: [PGSDisplay]]()
        var pending = 0
        var lastFlush = Date()

        func flush(final: Bool) {
            for (n, p) in parsers {
                let done = final ? p.takeAll() : p.takeFinished()
                if !done.isEmpty { pgs[n, default: []].append(contentsOf: done) }
            }
            if !text.isEmpty || !pgs.isEmpty { batch(text, pgs) }
            text.removeAll()
            pgs.removeAll()
            pending = 0
            lastFlush = Date()
        }

        func handle(_ pkt: MKVPacket) {
            guard let t = byNumber[pkt.track] else { return }
            if t.isBitmap {
                let parser = parsers[pkt.track] ?? PGSParser()
                parsers[pkt.track] = parser
                parser.feed(pkt.data, pts: pkt.pts)
            } else {
                let s = cleanText(String(decoding: pkt.data, as: UTF8.self), codec: t.info.codecID)
                let end = pkt.pts + (pkt.duration ?? 5_000_000_000)
                if !s.isEmpty { text[pkt.track, default: []].append(TextCue(start: pkt.pts, end: end, text: s)) }
            }
            pending += 1
            if pending >= 50 || Date().timeIntervalSince(lastFlush) > 0.25 { flush(final: false) }
        }

        let indexed = file.cues.filter { byNumber[$0.track] != nil && $0.block != nil && $0.time <= limit }
            .map { (time: $0.time, cluster: $0.pos, block: $0.block!) }
            .sorted { ($0.time, $0.cluster, $0.block) < ($1.time, $1.cluster, $1.block) }
        let reader = MKVReader(file: file, tracks: Set(byNumber.keys))
        var seen = Set<Int>()           // several cue points can name the same block
        for c in indexed where seen.insert(c.cluster + c.block).inserted {
            reader.block(cluster: c.cluster, relativePosition: c.block).filter { $0.pts <= limit }.forEach(handle)
        }

        let unindexed = Set(byNumber.keys).subtracting(file.cues.filter { $0.block != nil }.map(\.track))
        if !unindexed.isEmpty {
            let walker = MKVReader(file: file, tracks: unindexed)
            while let pkt = walker.next(), pkt.pts <= limit { handle(pkt) }
        }
        flush(final: true)
    }

    static func cleanText(_ raw: String, codec: String) -> String {
        var s = raw
        if codec.contains("ASS") || codec.contains("SSA") {
            // ReadOrder, Layer, Style, Name, MarginL, MarginR, MarginV, Effect, Text
            let parts = s.split(separator: ",", maxSplits: 8, omittingEmptySubsequences: false)
            if parts.count == 9 { s = String(parts[8]) }
            s = s.replacingOccurrences(of: "\\N", with: "\n")
                .replacingOccurrences(of: "\\n", with: "\n")
                .replacingOccurrences(of: "\\h", with: " ")
            s = s.replacingOccurrences(of: "\\{[^}]*\\}", with: "", options: .regularExpression)
        }
        s = s.replacingOccurrences(of: "\r\n", with: "\n")
        s = s.replacingOccurrences(of: "\\{\\\\[^}]*\\}", with: "", options: .regularExpression)   // {\an8} in SRT
        s = s.replacingOccurrences(of: "<(?!/?[ib]>)[^>]*>", with: "", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Rendering

struct SubtitleSprite {
    let image: CGImage
    let rect: CGRect     // in points, bottom-left origin, in the coordinate space of `bounds`
}

enum SubtitleRenderer {
    /// Builds the images for the given active cues. `videoRect` is where the picture is drawn inside `bounds`.
    static func sprites(track: SubtitleTrack, indices: [Int], bounds: CGRect, videoRect: CGRect,
                        scale: CGFloat) -> [SubtitleSprite] {
        guard !indices.isEmpty, videoRect.width > 0 else { return [] }
        if track.isBitmap {
            return indices.flatMap { pgsSprites(track.pgs[$0], bounds: bounds, videoRect: videoRect) }
        }
        let text = indices.map { track.textCues[$0].text }.joined(separator: "\n")
        guard let s = textSprite(text, bounds: bounds, videoRect: videoRect, scale: scale) else { return [] }
        return [s]
    }

    private static func pgsSprites(_ d: PGSDisplay, bounds: CGRect, videoRect: CGRect) -> [SubtitleSprite] {
        // The PGS canvas is usually the full Blu-ray frame (e.g. 1920x1080) while the video may be
        // cropped (1920x804). Map the canvas onto the video by width, centred, then keep it on screen.
        let cw = CGFloat(max(d.canvasWidth, 1)), ch = CGFloat(max(d.canvasHeight, 1))
        let s = videoRect.width / cw
        let canvas = CGRect(x: videoRect.midX - cw * s / 2, y: videoRect.midY - ch * s / 2, width: cw * s, height: ch * s)
        var out = [SubtitleSprite]()
        for o in d.objects {
            guard let img = o.makeImage() else { continue }
            let w = CGFloat(img.width) * s, h = CGFloat(img.height) * s
            var r = CGRect(x: canvas.minX + CGFloat(o.x) * s, y: canvas.maxY - CGFloat(o.y) * s - h, width: w, height: h)
            if r.minY < bounds.minY + 4 { r.origin.y = bounds.minY + 4 }
            if r.maxY > bounds.maxY - 4 { r.origin.y = bounds.maxY - 4 - h }
            r.origin.x = min(max(r.minX, bounds.minX), bounds.maxX - w)
            out.append(SubtitleSprite(image: img, rect: r))
        }
        return out
    }

    private static func attributed(_ text: String, fontSize: CGFloat, outline: Bool) -> NSAttributedString {
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        para.lineBreakMode = .byWordWrapping
        let out = NSMutableAttributedString()
        var italic = false, bold = false
        var rest = Substring(text)
        while !rest.isEmpty {
            if let r = rest.range(of: "<[/]?[ibIB]>", options: .regularExpression), r.lowerBound == rest.startIndex {
                let tag = rest[r].lowercased()
                switch tag {
                case "<i>": italic = true
                case "</i>": italic = false
                case "<b>": bold = true
                default: bold = false
                }
                rest = rest[r.upperBound...]
                continue
            }
            let next = rest.range(of: "<[/]?[ibIB]>", options: .regularExpression)?.lowerBound ?? rest.endIndex
            let chunk = String(rest[rest.startIndex..<next])
            rest = rest[next...]
            var font = NSFont.systemFont(ofSize: fontSize, weight: bold ? .bold : .semibold)
            if italic { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
            var attrs: [NSAttributedString.Key: Any] = [.font: font, .paragraphStyle: para]
            if outline {
                let shadow = NSShadow()
                shadow.shadowColor = NSColor.black.withAlphaComponent(0.8)
                shadow.shadowBlurRadius = fontSize * 0.08
                shadow.shadowOffset = NSSize(width: 0, height: -fontSize * 0.03)
                attrs[.strokeColor] = NSColor.black
                attrs[.strokeWidth] = 14.0
                attrs[.foregroundColor] = NSColor.black
                attrs[.shadow] = shadow
            } else {
                attrs[.foregroundColor] = NSColor.white
            }
            out.append(NSAttributedString(string: chunk, attributes: attrs))
        }
        return out
    }

    private static func textSprite(_ text: String, bounds: CGRect, videoRect: CGRect, scale: CGFloat) -> SubtitleSprite? {
        let fontSize = max(14, min(videoRect.height * 0.058, videoRect.width * 0.032))
        let fill = attributed(text, fontSize: fontSize, outline: false)
        let stroke = attributed(text, fontSize: fontSize, outline: true)
        let maxWidth = videoRect.width * 0.9
        let opts: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        let tb = fill.boundingRect(with: NSSize(width: maxWidth, height: 10_000), options: opts)
        let pad = ceil(fontSize * 0.2)
        let size = CGSize(width: ceil(tb.width) + pad * 2, height: ceil(tb.height) + pad * 2)
        guard let ctx = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale),
                                  bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        let r = CGRect(x: pad, y: pad, width: ceil(tb.width), height: ceil(tb.height))
        stroke.draw(with: r, options: opts)
        fill.draw(with: r, options: opts)
        NSGraphicsContext.restoreGraphicsState()
        guard let img = ctx.makeImage() else { return nil }
        let bottom = max(videoRect.minY + videoRect.height * 0.05, bounds.minY + 4)
        let rect = CGRect(x: videoRect.midX - size.width / 2, y: bottom, width: size.width, height: size.height)
        return SubtitleSprite(image: img, rect: rect)
    }
}
