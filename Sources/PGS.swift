import Foundation
import CoreGraphics

/// One bitmap of a PGS display set, kept RLE-encoded until it is actually shown.
struct PGSObject {
    let rle: Data
    let width: Int
    let height: Int
    let x: Int               // position on the PGS canvas (top-left origin)
    let y: Int
    let crop: CGRect?        // crop rectangle inside the object, if any
    let palette: [UInt8]     // 256 premultiplied RGBA entries

    func makeImage() -> CGImage? {
        guard width > 0, height > 0 else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        rle.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
            let src = buf.bindMemory(to: UInt8.self)
            var i = 0, x = 0, y = 0
            func put(_ color: Int, _ count: Int) {
                guard y < height else { return }
                let n = min(count, width - x)
                if n > 0 && palette[color * 4 + 3] != 0 {
                    var o = (y * width + x) * 4
                    for _ in 0..<n {
                        pixels[o] = palette[color * 4]
                        pixels[o + 1] = palette[color * 4 + 1]
                        pixels[o + 2] = palette[color * 4 + 2]
                        pixels[o + 3] = palette[color * 4 + 3]
                        o += 4
                    }
                }
                x += max(n, 0)
            }
            while i < src.count && y < height {
                let b = Int(src[i]); i += 1
                if b != 0 { put(b, 1); continue }
                guard i < src.count else { break }
                let f = Int(src[i]); i += 1
                if f == 0 { x = 0; y += 1; continue }        // end of line
                var count = f & 0x3F
                if f & 0x40 != 0 {
                    guard i < src.count else { break }
                    count = (count << 8) | Int(src[i]); i += 1
                }
                var color = 0
                if f & 0x80 != 0 {
                    guard i < src.count else { break }
                    color = Int(src[i]); i += 1
                }
                put(color, count)
            }
        }
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let img = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                bytesPerRow: width * 4, space: cs,
                                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { return nil }
        if let c = crop { return img.cropping(to: c) }
        return img
    }
}

/// A PGS screen: a set of bitmaps shown from `start` until `end` (nanoseconds).
struct PGSDisplay {
    let start: Int64
    var end: Int64
    let canvasWidth: Int
    let canvasHeight: Int
    let objects: [PGSObject]
}

/// Stateful parser for the HDMV PGS segment stream (palette/object/composition segments).
/// In Matroska every block holds whole segments: [type:1][length:2][payload].
final class PGSParser {
    private struct Composition {
        let objectID: Int, x: Int, y: Int
        let crop: CGRect?
    }
    private struct ObjectBuffer {
        var width = 0, height = 0
        var data = Data()
    }

    private var palettes = [Int: [UInt8]]()
    private var objects = [Int: ObjectBuffer]()
    private var canvas = (w: 1920, h: 1080)
    private var paletteID = 0
    private var compositions = [Composition]()
    private var setStart: Int64 = 0

    /// Displays completed so far. The last one stays open (end == .max) until the next display set.
    private(set) var displays = [PGSDisplay]()

    func feed(_ data: Data, pts: Int64) {
        let b = [UInt8](data)
        var i = 0
        while i + 3 <= b.count {
            let type = b[i]
            let len = Int(b[i + 1]) << 8 | Int(b[i + 2])
            i += 3
            guard i + len <= b.count else { break }
            let seg = Array(b[i..<(i + len)])
            i += len
            switch type {
            case 0x16: parsePCS(seg, pts: pts)
            case 0x14: parsePDS(seg)
            case 0x15: parseODS(seg)
            case 0x80: finishDisplaySet()
            default: break     // 0x17 window definitions are not needed for rendering
            }
        }
    }

    private func u16(_ s: [UInt8], _ o: Int) -> Int { Int(s[o]) << 8 | Int(s[o + 1]) }

    private func parsePCS(_ s: [UInt8], pts: Int64) {
        guard s.count >= 11 else { return }
        canvas = (u16(s, 0), u16(s, 2))
        let state = s[7]
        paletteID = Int(s[9])
        let count = Int(s[10])
        if state & 0x80 != 0 {          // epoch start: everything is redefined
            objects.removeAll()
            palettes.removeAll()
        }
        // A new display set ends whatever is on screen.
        if var last = displays.last, last.end == .max {
            last.end = pts
            displays[displays.count - 1] = last
        }
        setStart = pts
        compositions = []
        var o = 11
        for _ in 0..<count {
            guard o + 8 <= s.count else { break }
            let objID = u16(s, o)
            let cropped = s[o + 3] & 0x40 != 0
            let x = u16(s, o + 4), y = u16(s, o + 6)
            o += 8
            var crop: CGRect?
            if cropped, o + 8 <= s.count {
                crop = CGRect(x: u16(s, o), y: u16(s, o + 2), width: u16(s, o + 4), height: u16(s, o + 6))
                o += 8
            }
            compositions.append(Composition(objectID: objID, x: x, y: y, crop: crop))
        }
    }

    private func parsePDS(_ s: [UInt8]) {
        guard s.count >= 2 else { return }
        let id = Int(s[0])
        var pal = palettes[id] ?? [UInt8](repeating: 0, count: 256 * 4)
        var o = 2
        while o + 5 <= s.count {
            let idx = Int(s[o])
            let yy = Double(s[o + 1]), cr = Double(s[o + 2]), cb = Double(s[o + 3]), a = Double(s[o + 4])
            o += 5
            // BT.709, limited range
            let yl = (yy - 16) * 255 / 219
            let crn = (cr - 128) * 255 / 224, cbn = (cb - 128) * 255 / 224
            let r = yl + 1.5748 * crn
            let g = yl - 0.1873 * cbn - 0.4681 * crn
            let bl = yl + 1.8556 * cbn
            func clamp(_ v: Double) -> UInt8 { UInt8(max(0, min(255, v * a / 255)).rounded()) }
            pal[idx * 4] = clamp(r)
            pal[idx * 4 + 1] = clamp(g)
            pal[idx * 4 + 2] = clamp(bl)
            pal[idx * 4 + 3] = UInt8(a)
        }
        palettes[id] = pal
    }

    private func parseODS(_ s: [UInt8]) {
        guard s.count >= 4 else { return }
        let id = u16(s, 0)
        let seq = s[3]
        if seq & 0x80 != 0 {                  // first fragment carries the dimensions
            guard s.count >= 11 else { return }
            var ob = ObjectBuffer()
            ob.width = u16(s, 7)
            ob.height = u16(s, 9)
            ob.data = Data(s[11...])
            objects[id] = ob
        } else if var ob = objects[id] {
            ob.data.append(contentsOf: s[4...])
            objects[id] = ob
        }
    }

    private func finishDisplaySet() {
        guard !compositions.isEmpty else { return }       // an empty composition just clears the screen
        let pal = palettes[paletteID] ?? [UInt8](repeating: 0, count: 256 * 4)
        var objs = [PGSObject]()
        for c in compositions {
            guard let ob = objects[c.objectID], ob.width > 0 else { continue }
            objs.append(PGSObject(rle: ob.data, width: ob.width, height: ob.height,
                                  x: c.x, y: c.y, crop: c.crop, palette: pal))
        }
        guard !objs.isEmpty else { return }
        if var last = displays.last, last.end == .max || last.end > setStart {
            last.end = setStart
            displays[displays.count - 1] = last
        }
        displays.append(PGSDisplay(start: setStart, end: .max, canvasWidth: canvas.w,
                                   canvasHeight: canvas.h, objects: objs))
    }

    /// Hands over finished displays (all but a still-open last one) and forgets them.
    func takeFinished() -> [PGSDisplay] {
        var out = displays
        if let last = out.last, last.end == .max {
            out.removeLast()
            displays = [last]
        } else {
            displays = []
        }
        return out
    }

    func takeAll() -> [PGSDisplay] {
        defer { displays = [] }
        return displays
    }
}
