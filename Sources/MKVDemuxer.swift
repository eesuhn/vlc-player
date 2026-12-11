import Foundation
import Compression

// Matroska / EBML element IDs we care about.
enum EBMLID {
    static let ebmlHeader: UInt32 = 0x1A45DFA3
    static let segment: UInt32 = 0x18538067
    static let seekHead: UInt32 = 0x114D9B74
    static let seek: UInt32 = 0x4DBB
    static let seekID: UInt32 = 0x53AB
    static let seekPosition: UInt32 = 0x53AC
    static let info: UInt32 = 0x1549A966
    static let timecodeScale: UInt32 = 0x2AD7B1
    static let duration: UInt32 = 0x4489
    static let title: UInt32 = 0x7BA9
    static let tracks: UInt32 = 0x1654AE6B
    static let trackEntry: UInt32 = 0xAE
    static let trackNumber: UInt32 = 0xD7
    static let trackType: UInt32 = 0x83
    static let codecID: UInt32 = 0x86
    static let codecPrivate: UInt32 = 0x63A2
    static let language: UInt32 = 0x22B59C
    static let languageBCP47: UInt32 = 0x22B59D
    static let name: UInt32 = 0x536E
    static let flagDefault: UInt32 = 0x88
    static let flagForced: UInt32 = 0x55AA
    static let defaultDuration: UInt32 = 0x23E383
    static let video: UInt32 = 0xE0
    static let pixelWidth: UInt32 = 0xB0
    static let pixelHeight: UInt32 = 0xBA
    static let displayWidth: UInt32 = 0x54B0
    static let displayHeight: UInt32 = 0x54BA
    static let audio: UInt32 = 0xE1
    static let samplingFrequency: UInt32 = 0xB5
    static let channels: UInt32 = 0x9F
    static let contentEncodings: UInt32 = 0x6D80
    static let contentEncoding: UInt32 = 0x6240
    static let contentCompression: UInt32 = 0x5034
    static let contentCompAlgo: UInt32 = 0x4254
    static let contentCompSettings: UInt32 = 0x4255
    static let cues: UInt32 = 0x1C53BB6B
    static let cuePoint: UInt32 = 0xBB
    static let cueTime: UInt32 = 0xB3
    static let cueTrackPositions: UInt32 = 0xB7
    static let cueTrack: UInt32 = 0xF7
    static let cueClusterPosition: UInt32 = 0xF1
    static let cueRelativePosition: UInt32 = 0xF0
    static let cluster: UInt32 = 0x1F43B675
    static let clusterTimecode: UInt32 = 0xE7
    static let simpleBlock: UInt32 = 0xA3
    static let blockGroup: UInt32 = 0xA0
    static let block: UInt32 = 0xA1
    static let blockDuration: UInt32 = 0x9B
    static let referenceBlock: UInt32 = 0xFB
}

enum MKVError: Error, CustomStringConvertible {
    case open(String), notMatroska, noSegment
    var description: String {
        switch self {
        case .open(let s): return "cannot open file: \(s)"
        case .notMatroska: return "not a Matroska/WebM file"
        case .noSegment: return "no Segment element found"
        }
    }
}

struct MKVTrack {
    static let typeVideo = 1, typeAudio = 2, typeSubtitle = 17

    var number = 0
    var type = 0
    var codecID = ""
    var codecPrivate: Data?
    var language = "eng"
    var name = ""
    var isDefault = true
    var isForced = false
    var defaultDuration: Int64 = 0      // nanoseconds
    var pixelWidth = 0, pixelHeight = 0
    var displayWidth = 0, displayHeight = 0
    var sampleRate = 8000.0
    var channels = 1
    var zlibCompressed = false
    var strippedHeader: Data?

    var label: String {
        var parts = [String]()
        if !name.isEmpty { parts.append(name) }
        parts.append(language)
        parts.append(codecID)
        return "#\(number) " + parts.joined(separator: " · ")
    }
}

struct MKVPacket {
    let track: Int
    let pts: Int64          // nanoseconds
    let duration: Int64?    // nanoseconds
    let keyframe: Bool
    let data: Data
}

struct EBMLElement {
    let id: UInt32
    let start: Int
    let dataStart: Int
    let size: Int
    let unknownSize: Bool
    var end: Int { dataStart + size }
}

/// A memory-mapped Matroska file plus its parsed headers (Info, Tracks, Cues).
final class MKVFile {
    let path: String
    let base: UnsafePointer<UInt8>
    let length: Int
    private let fd: Int32
    private(set) var segmentStart = 0
    private(set) var segmentEnd = 0
    private(set) var firstCluster = 0
    private(set) var timecodeScale: Int64 = 1_000_000
    private(set) var duration: Double = 0        // seconds
    private(set) var title = ""
    private(set) var tracks: [MKVTrack] = []
    /// `pos` is the cluster's file offset; `block`, when the muxer wrote CueRelativePosition, is the offset of
    /// the indexed block inside that cluster's data (mkvmerge indexes every subtitle block this way).
    private(set) var cues: [(track: Int, time: Int64, pos: Int, block: Int?)] = []

    init(path: String) throws {
        self.path = path
        fd = open(path, O_RDONLY)
        guard fd >= 0 else { throw MKVError.open(String(cString: strerror(errno))) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_size > 0 else { close(fd); throw MKVError.open("empty file") }
        length = Int(st.st_size)
        guard let p = mmap(nil, length, PROT_READ, MAP_PRIVATE, fd, 0), p != MAP_FAILED else {
            close(fd)
            throw MKVError.open("mmap failed")
        }
        base = UnsafePointer(p.assumingMemoryBound(to: UInt8.self))
        try parseHeaders()
        if duration > 0 { readAhead = min(max(Int(Double(length) / duration * 10), 8 << 20), 64 << 20) }
    }

    deinit {
        munmap(UnsafeMutableRawPointer(mutating: base), length)
        close(fd)
    }

    func track(_ number: Int) -> MKVTrack? { tracks.first { $0.number == number } }

    // MARK: Read-ahead

    /// About 10 s of media at the file's average bitrate (8-64 MB): how far sequential readers keep the
    /// page cache filled ahead of themselves.
    private(set) var readAhead = 8 << 20

    /// Asks the kernel to read `range` into the page cache in the background (F_RDADVISE doesn't block),
    /// so the mmap'd pages are resident when the feed reaches them instead of faulting to disk on its queue.
    func prefetch(_ range: Range<Int>) {
        guard !range.isEmpty else { return }
        var advice = radvisory(ra_offset: off_t(range.lowerBound), ra_count: Int32(range.count))
        _ = fcntl(fd, F_RDADVISE, &advice)
    }

    // MARK: EBML primitives

    /// Reads a variable-length integer. Returns (value, length, allOnes) where allOnes marks "unknown size".
    func readVint(_ p: Int) -> (value: UInt64, len: Int, allOnes: Bool)? {
        guard p < length else { return nil }
        let first = base[p]
        guard first != 0 else { return nil }
        let len = first.leadingZeroBitCount + 1
        guard p + len <= length else { return nil }
        var v = UInt64(first) & ((UInt64(1) << UInt64(8 - len)) - 1)
        for i in 1..<len { v = (v << 8) | UInt64(base[p + i]) }
        return (v, len, v == (UInt64(1) << UInt64(7 * len)) - 1)
    }

    func element(at p: Int, limit: Int) -> EBMLElement? {
        guard p < limit, p < length else { return nil }
        let first = base[p]
        guard first != 0 else { return nil }
        let idLen = first.leadingZeroBitCount + 1
        guard idLen <= 4, p + idLen < limit else { return nil }
        var id: UInt32 = 0
        for i in 0..<idLen { id = (id << 8) | UInt32(base[p + i]) }
        guard let sz = readVint(p + idLen) else { return nil }
        let dataStart = p + idLen + sz.len
        let maxSize = min(limit, length) - dataStart
        guard maxSize >= 0 else { return nil }
        if sz.allOnes {
            return EBMLElement(id: id, start: p, dataStart: dataStart, size: maxSize, unknownSize: true)
        }
        return EBMLElement(id: id, start: p, dataStart: dataStart, size: min(Int(clamping: sz.value), maxSize), unknownSize: false)
    }

    func children(of e: EBMLElement) -> [EBMLElement] {
        var out = [EBMLElement]()
        var p = e.dataStart
        while let c = element(at: p, limit: e.end) {
            out.append(c)
            if c.unknownSize { break }
            p = c.end
        }
        return out
    }

    func uint(_ e: EBMLElement) -> UInt64 {
        var v: UInt64 = 0
        for i in 0..<min(e.size, 8) { v = (v << 8) | UInt64(base[e.dataStart + i]) }
        return v
    }

    func float(_ e: EBMLElement) -> Double {
        let bits = uint(e)
        if e.size == 4 { return Double(Float(bitPattern: UInt32(truncatingIfNeeded: bits))) }
        if e.size == 8 { return Double(bitPattern: bits) }
        return 0
    }

    func data(_ e: EBMLElement) -> Data { Data(bytes: base + e.dataStart, count: e.size) }

    func string(_ e: EBMLElement) -> String {
        var d = data(e)
        while let last = d.last, last == 0 { d.removeLast() }
        return String(decoding: d, as: UTF8.self)
    }

    // MARK: Header parsing

    private func parseHeaders() throws {
        guard let header = element(at: 0, limit: length), header.id == EBMLID.ebmlHeader else {
            throw MKVError.notMatroska
        }
        var p = header.end
        var seg: EBMLElement?
        while let e = element(at: p, limit: length) {
            if e.id == EBMLID.segment { seg = e; break }
            if e.unknownSize { break }
            p = e.end
        }
        guard let segment = seg else { throw MKVError.noSegment }
        segmentStart = segment.dataStart
        segmentEnd = segment.end

        var seekTargets = [UInt32: Int]()
        var seen = Set<UInt32>()
        p = segmentStart
        while let e = element(at: p, limit: segmentEnd) {
            seen.insert(e.id)
            switch e.id {
            case EBMLID.seekHead: parseSeekHead(e, into: &seekTargets)
            case EBMLID.info: parseInfo(e)
            case EBMLID.tracks: parseTracks(e)
            case EBMLID.cues: parseCues(e)
            case EBMLID.cluster: if firstCluster == 0 { firstCluster = e.start }
            default: break
            }
            if firstCluster != 0 || e.unknownSize { break }
            p = e.end
        }
        // Elements stored after the clusters (typically Cues) are found through the SeekHead.
        for (id, rel) in seekTargets where !seen.contains(id) {
            guard let e = element(at: segmentStart + rel, limit: segmentEnd), e.id == id else { continue }
            switch id {
            case EBMLID.info: parseInfo(e)
            case EBMLID.tracks: parseTracks(e)
            case EBMLID.cues: parseCues(e)
            default: break
            }
        }
        if firstCluster == 0 { firstCluster = p }
    }

    private func parseSeekHead(_ e: EBMLElement, into targets: inout [UInt32: Int]) {
        for s in children(of: e) where s.id == EBMLID.seek {
            var id: UInt32 = 0, pos = -1
            for c in children(of: s) {
                if c.id == EBMLID.seekID { id = UInt32(truncatingIfNeeded: uint(c)) }
                if c.id == EBMLID.seekPosition { pos = Int(uint(c)) }
            }
            if id != 0, pos >= 0, targets[id] == nil { targets[id] = pos }
        }
    }

    private func parseInfo(_ e: EBMLElement) {
        var rawDuration = 0.0
        for c in children(of: e) {
            switch c.id {
            case EBMLID.timecodeScale: timecodeScale = Int64(uint(c))
            case EBMLID.duration: rawDuration = float(c)
            case EBMLID.title: title = string(c)
            default: break
            }
        }
        duration = rawDuration * Double(timecodeScale) / 1e9
    }

    private func parseTracks(_ e: EBMLElement) {
        tracks = []
        for te in children(of: e) where te.id == EBMLID.trackEntry {
            var t = MKVTrack()
            var bcp47: String?
            for c in children(of: te) {
                switch c.id {
                case EBMLID.trackNumber: t.number = Int(uint(c))
                case EBMLID.trackType: t.type = Int(uint(c))
                case EBMLID.codecID: t.codecID = string(c)
                case EBMLID.codecPrivate: t.codecPrivate = data(c)
                case EBMLID.language: t.language = string(c)
                case EBMLID.languageBCP47: bcp47 = string(c)
                case EBMLID.name: t.name = string(c)
                case EBMLID.flagDefault: t.isDefault = uint(c) != 0
                case EBMLID.flagForced: t.isForced = uint(c) != 0
                case EBMLID.defaultDuration: t.defaultDuration = Int64(uint(c))
                case EBMLID.video:
                    for v in children(of: c) {
                        switch v.id {
                        case EBMLID.pixelWidth: t.pixelWidth = Int(uint(v))
                        case EBMLID.pixelHeight: t.pixelHeight = Int(uint(v))
                        case EBMLID.displayWidth: t.displayWidth = Int(uint(v))
                        case EBMLID.displayHeight: t.displayHeight = Int(uint(v))
                        default: break
                        }
                    }
                case EBMLID.audio:
                    for a in children(of: c) {
                        if a.id == EBMLID.samplingFrequency { t.sampleRate = float(a) }
                        if a.id == EBMLID.channels { t.channels = Int(uint(a)) }
                    }
                case EBMLID.contentEncodings:
                    for enc in children(of: c) where enc.id == EBMLID.contentEncoding {
                        for comp in children(of: enc) where comp.id == EBMLID.contentCompression {
                            var algo: UInt64 = 0
                            var settings: Data?
                            for x in children(of: comp) {
                                if x.id == EBMLID.contentCompAlgo { algo = uint(x) }
                                if x.id == EBMLID.contentCompSettings { settings = data(x) }
                            }
                            if algo == 0 { t.zlibCompressed = true }
                            if algo == 3 { t.strippedHeader = settings }
                        }
                    }
                default: break
                }
            }
            if let b = bcp47, !b.isEmpty { t.language = b }
            if t.displayWidth == 0 { t.displayWidth = t.pixelWidth }
            if t.displayHeight == 0 { t.displayHeight = t.pixelHeight }
            tracks.append(t)
        }
    }

    private func parseCues(_ e: EBMLElement) {
        var out = [(track: Int, time: Int64, pos: Int, block: Int?)]()
        for cp in children(of: e) where cp.id == EBMLID.cuePoint {
            var time: Int64 = 0
            var positions = [(Int, Int, Int?)]()
            for c in children(of: cp) {
                if c.id == EBMLID.cueTime { time = Int64(uint(c)) * timecodeScale }
                if c.id == EBMLID.cueTrackPositions {
                    var trk = 0, pos = -1
                    var rel: Int?
                    for x in children(of: c) {
                        if x.id == EBMLID.cueTrack { trk = Int(uint(x)) }
                        if x.id == EBMLID.cueClusterPosition { pos = Int(uint(x)) }
                        if x.id == EBMLID.cueRelativePosition { rel = Int(uint(x)) }
                    }
                    if pos >= 0 { positions.append((trk, segmentStart + pos, rel)) }
                }
            }
            for (trk, pos, rel) in positions { out.append((trk, time, pos, rel)) }
        }
        cues = out.sorted { $0.time < $1.time }
    }
}

/// Sequential packet reader over the clusters of an MKVFile. Each reader has its own cursor,
/// so playback and the subtitle pre-scan can run independently.
final class MKVReader {
    let file: MKVFile
    private let wanted: Set<Int>?
    private var pos: Int
    private var clusterEnd = 0
    private var clusterTime: Int64 = 0
    private var pending: [MKVPacket] = []
    private var prefetchedTo = 0

    init(file: MKVFile, tracks: Set<Int>? = nil) {
        self.file = file
        self.wanted = tracks
        self.pos = file.firstCluster
    }

    func next() -> MKVPacket? {
        if !pending.isEmpty { return pending.removeFirst() }
        while true {
            if pos >= clusterEnd {
                guard let e = file.element(at: pos, limit: file.segmentEnd) else { return nil }
                if e.id == EBMLID.cluster {
                    clusterEnd = e.end
                    clusterTime = 0
                    pos = e.dataStart
                    if pos + file.readAhead / 2 > prefetchedTo {      // top the window up once half is consumed
                        let end = min(pos + file.readAhead, file.length)
                        file.prefetch(max(pos, prefetchedTo)..<end)
                        prefetchedTo = end
                    }
                } else {
                    if e.unknownSize { return nil }
                    pos = e.end
                }
                continue
            }
            guard let e = file.element(at: pos, limit: clusterEnd) else {
                pos = clusterEnd            // corrupt data: skip the rest of this cluster
                continue
            }
            if e.id == EBMLID.cluster {     // next cluster after an unknown-size cluster
                clusterEnd = pos
                continue
            }
            pos = e.end
            parse(e)
            if !pending.isEmpty { return pending.removeFirst() }
        }
    }

    /// Reads the one block a cue points at (cluster offset + CueRelativePosition) without walking the
    /// cluster, so indexed tracks can be read without touching the rest of the file. Leaves the
    /// sequential cursor used by `next()` alone.
    func block(cluster: Int, relativePosition: Int) -> [MKVPacket] {
        guard let c = file.element(at: cluster, limit: file.segmentEnd), c.id == EBMLID.cluster,
              let e = file.element(at: c.dataStart + relativePosition, limit: c.end),
              e.id == EBMLID.simpleBlock || e.id == EBMLID.blockGroup else { return [] }
        let (savedTime, savedPending) = (clusterTime, pending)
        defer { (clusterTime, pending) = (savedTime, savedPending) }
        clusterTime = 0
        var p = c.dataStart
        while p < e.start, let x = file.element(at: p, limit: c.end) {     // Timecode leads, maybe after a CRC-32
            if x.id == EBMLID.clusterTimecode { clusterTime = Int64(file.uint(x)); break }
            p = x.end
        }
        pending = []
        parse(e)
        return pending
    }

    private func parse(_ e: EBMLElement) {
        switch e.id {
        case EBMLID.clusterTimecode:
            clusterTime = Int64(file.uint(e))
        case EBMLID.simpleBlock:
            parseBlock(start: e.dataStart, end: e.end, duration: nil, simple: true, referenced: false)
        case EBMLID.blockGroup:
            var blk: EBMLElement?
            var dur: Int64?
            var referenced = false
            for c in file.children(of: e) {
                switch c.id {
                case EBMLID.block: blk = c
                case EBMLID.blockDuration: dur = Int64(file.uint(c))
                case EBMLID.referenceBlock: referenced = true
                default: break
                }
            }
            if let b = blk {
                parseBlock(start: b.dataStart, end: b.end, duration: dur, simple: false, referenced: referenced)
            }
        default:
            break
        }
    }

    /// Positions the reader at the cluster holding the last cue point at or before `time` (ns)
    /// for `track`. Returns the cue time, i.e. where decoding will actually start.
    @discardableResult
    func seek(to time: Int64, track: Int) -> Int64 {
        pending.removeAll()
        clusterEnd = 0
        prefetchedTo = 0
        var trackCues = file.cues.filter { $0.track == track }
        if trackCues.isEmpty { trackCues = file.cues }
        if !trackCues.isEmpty {
            var best = trackCues[0]
            for c in trackCues {
                if c.time <= time { best = c } else { break }
            }
            pos = best.pos
            return best.time
        }
        // No index: walk the clusters and read their timecodes.
        var p = file.firstCluster
        var bestPos = p
        var bestTime: Int64 = 0
        while let e = file.element(at: p, limit: file.segmentEnd), !e.unknownSize {
            if e.id == EBMLID.cluster,
               let tc = file.element(at: e.dataStart, limit: e.end), tc.id == EBMLID.clusterTimecode {
                let t = Int64(file.uint(tc)) * file.timecodeScale
                if t > time { break }
                bestPos = e.start
                bestTime = t
            }
            p = e.end
        }
        pos = bestPos
        return bestTime
    }

    private func parseBlock(start: Int, end: Int, duration: Int64?, simple: Bool, referenced: Bool) {
        guard let tv = file.readVint(start) else { return }
        let trackNum = Int(tv.value)
        if let w = wanted, !w.contains(trackNum) { return }
        var p = start + tv.len
        guard p + 3 <= end else { return }
        let rel = Int16(bitPattern: UInt16(file.base[p]) << 8 | UInt16(file.base[p + 1]))
        let flags = file.base[p + 2]
        p += 3
        let keyframe = simple ? (flags & 0x80) != 0 : !referenced
        let lacing = (flags >> 1) & 3

        var sizes = [Int]()
        if lacing == 0 {
            sizes = [end - p]
        } else {
            guard p < end else { return }
            let count = Int(file.base[p]) + 1
            p += 1
            switch lacing {
            case 1: // Xiph
                for _ in 0..<(count - 1) {
                    var s = 0
                    while p < end {
                        let b = Int(file.base[p]); p += 1
                        s += b
                        if b != 255 { break }
                    }
                    sizes.append(s)
                }
            case 3: // EBML
                guard let first = file.readVint(p) else { return }
                p += first.len
                var s = Int(first.value)
                sizes.append(s)
                for _ in 1..<max(count - 1, 1) where count > 2 {
                    guard let d = file.readVint(p) else { return }
                    p += d.len
                    let bias = (1 << (7 * d.len - 1)) - 1
                    s += Int(d.value) - bias
                    sizes.append(s)
                }
            default: // fixed
                let each = (end - p) / count
                sizes = Array(repeating: each, count: count - 1)
            }
            let used = sizes.reduce(0, +)
            sizes.append(end - p - used)
        }

        let trackInfo = file.track(trackNum)
        let basePts = (clusterTime + Int64(rel)) * file.timecodeScale
        let dur = duration.map { $0 * file.timecodeScale }
        let frameDur = trackInfo?.defaultDuration ?? 0
        for (i, size) in sizes.enumerated() {
            guard size >= 0, p + size <= end else { return }
            var d = Data(bytes: file.base + p, count: size)
            p += size
            if let t = trackInfo {
                if t.zlibCompressed { d = inflateZlib(d) ?? d }
                if let h = t.strippedHeader { d = h + d }
            }
            pending.append(MKVPacket(track: trackNum, pts: basePts + Int64(i) * frameDur,
                                     duration: sizes.count == 1 ? dur : nil,
                                     keyframe: keyframe, data: d))
        }
    }
}

/// Inflates a zlib stream (RFC 1950) using Apple's Compression framework, which speaks raw deflate.
func inflateZlib(_ input: Data) -> Data? {
    guard input.count > 2 else { return nil }
    let raw = input.dropFirst(2)     // skip the 2-byte zlib header
    var output = Data()
    let chunk = 64 * 1024
    let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
    defer { dst.deallocate() }
    let streamPtr = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
    defer { streamPtr.deallocate() }
    guard compression_stream_init(streamPtr, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
        return nil
    }
    defer { compression_stream_destroy(streamPtr) }
    return raw.withUnsafeBytes { (src: UnsafeRawBufferPointer) -> Data? in
        guard let srcBase = src.bindMemory(to: UInt8.self).baseAddress else { return nil }
        streamPtr.pointee.src_ptr = srcBase
        streamPtr.pointee.src_size = src.count
        while true {
            streamPtr.pointee.dst_ptr = dst
            streamPtr.pointee.dst_size = chunk
            let status = compression_stream_process(streamPtr, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
            output.append(dst, count: chunk - streamPtr.pointee.dst_size)
            switch status {
            case COMPRESSION_STATUS_OK: continue
            case COMPRESSION_STATUS_END: return output
            default: return output.isEmpty ? nil : output
            }
        }
    }
}
