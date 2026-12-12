import AVFoundation
import AudioToolbox
import CoreMedia
import VideoToolbox

private let nsTimescale: CMTimeScale = 1_000_000_000

func cmTime(_ ns: Int64) -> CMTime { CMTime(value: ns, timescale: nsTimescale) }

// MARK: - Format descriptions

func makeVideoFormat(_ t: MKVTrack) -> CMVideoFormatDescription? {
    let codec: CMVideoCodecType
    let atom: String
    switch t.codecID {
    case "V_MPEGH/ISO/HEVC": codec = kCMVideoCodecType_HEVC; atom = "hvcC"
    case "V_MPEG4/ISO/AVC": codec = kCMVideoCodecType_H264; atom = "avcC"
    case "V_AV1": codec = kCMVideoCodecType_AV1; atom = "av1C"
    default: return nil
    }
    var ext: [CFString: Any] = [:]
    if let priv = t.codecPrivate {
        ext[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] = [atom: priv]
    }
    if t.displayWidth > 0, t.displayHeight > 0,
       t.displayWidth * t.pixelHeight != t.displayHeight * t.pixelWidth {
        ext[kCMFormatDescriptionExtension_PixelAspectRatio] = [
            kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing: t.displayWidth * t.pixelHeight,
            kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing: t.displayHeight * t.pixelWidth,
        ]
    }
    var fd: CMVideoFormatDescription?
    let st = CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault, codecType: codec,
                                            width: Int32(t.pixelWidth), height: Int32(t.pixelHeight),
                                            extensions: ext as CFDictionary, formatDescriptionOut: &fd)
    return st == noErr ? fd : nil
}

/// Wraps an AAC AudioSpecificConfig into an MPEG-4 ES_Descriptor, the magic cookie format AudioToolbox expects.
private func esdsCookie(_ asc: Data) -> Data {
    func descriptor(_ tag: UInt8, _ payload: Data) -> Data {
        let n = payload.count
        var d = Data([tag, 0x80 | UInt8((n >> 21) & 0x7F), 0x80 | UInt8((n >> 14) & 0x7F),
                      0x80 | UInt8((n >> 7) & 0x7F), UInt8(n & 0x7F)])
        d.append(payload)
        return d
    }
    var dcd = Data([0x40, 0x15, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])   // MPEG-4 audio, audio stream
    dcd.append(descriptor(0x05, asc))
    var es = Data([0, 0, 0])
    es.append(descriptor(0x04, dcd))
    es.append(descriptor(0x06, Data([0x02])))
    return descriptor(0x03, es)
}

func makeAudioFormat(_ t: MKVTrack) -> CMAudioFormatDescription? {
    var asbd = AudioStreamBasicDescription()
    asbd.mSampleRate = t.sampleRate
    asbd.mChannelsPerFrame = UInt32(t.channels)
    var cookie: Data?
    switch t.codecID {
    case let c where c.hasPrefix("A_AAC"):
        asbd.mFormatID = kAudioFormatMPEG4AAC
        asbd.mFramesPerPacket = 1024
        var asc = t.codecPrivate ?? Data()
        if asc.isEmpty {      // legacy A_AAC/MPEG4/LC etc. without CodecPrivate: synthesize an AAC-LC config
            let rates: [Double] = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]
            let idx = rates.firstIndex(of: t.sampleRate) ?? 3
            asc = Data([UInt8(2 << 3 | idx >> 1), UInt8((idx & 1) << 7 | t.channels << 3)])
        }
        cookie = esdsCookie(asc)
    case "A_AC3":
        asbd.mFormatID = kAudioFormatAC3
        asbd.mFramesPerPacket = 1536
    case "A_EAC3":
        asbd.mFormatID = kAudioFormatEnhancedAC3
        asbd.mFramesPerPacket = 1536
    default:
        return nil
    }
    if let c = cookie {
        var info = asbd
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let st = c.withUnsafeBytes {
            AudioFormatGetProperty(kAudioFormatProperty_FormatInfo, UInt32(c.count), $0.baseAddress, &size, &info)
        }
        if st == noErr { asbd = info }
    }
    var fd: CMAudioFormatDescription?
    let st: OSStatus = cookie.map { c in
        c.withUnsafeBytes {
            CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
                                           magicCookieSize: c.count, magicCookie: $0.baseAddress,
                                           extensions: nil, formatDescriptionOut: &fd)
        }
    } ?? CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
                                        magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &fd)
    return st == noErr ? fd : nil
}

private func makeBlockBuffer(_ data: Data) -> CMBlockBuffer? {
    var bb: CMBlockBuffer?
    guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: data.count,
                                             blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                                             offsetToData: 0, dataLength: data.count,
                                             flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &bb) == noErr,
          let block = bb else { return nil }
    let st = data.withUnsafeBytes {
        CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: data.count)
    }
    return st == noErr ? block : nil
}

func makeVideoSample(_ p: MKVPacket, format: CMFormatDescription, frameDuration: Int64) -> CMSampleBuffer? {
    guard !p.data.isEmpty, let block = makeBlockBuffer(p.data) else { return nil }
    var timing = CMSampleTimingInfo(duration: frameDuration > 0 ? cmTime(frameDuration) : .invalid,
                                    presentationTimeStamp: cmTime(p.pts), decodeTimeStamp: .invalid)
    var size = p.data.count
    var sb: CMSampleBuffer?
    guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
                                    sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                    sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sb) == noErr,
          let sample = sb else { return nil }
    if !p.keyframe, let arr = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(arr) > 0 {
        let dict = unsafeBitCast(CFArrayGetValueAtIndex(arr, 0), to: CFMutableDictionary.self)
        CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                             Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
    }
    return sample
}

/// Wraps a decoded frame for the video renderer.
private func makeImageSample(_ image: CVImageBuffer, format: CMVideoFormatDescription, pts: CMTime, duration: CMTime) -> CMSampleBuffer? {
    var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
    var sb: CMSampleBuffer?
    let st = CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: image, formatDescription: format,
                                                      sampleTiming: &timing, sampleBufferOut: &sb)
    return st == noErr ? sb : nil
}

private func makeAudioSample(_ p: MKVPacket, format: CMAudioFormatDescription, pts: CMTime) -> CMSampleBuffer? {
    guard !p.data.isEmpty, let block = makeBlockBuffer(p.data) else { return nil }
    var desc = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(p.data.count))
    var sb: CMSampleBuffer?
    let st = CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: kCFAllocatorDefault, dataBuffer: block,
                                                                  formatDescription: format, sampleCount: 1,
                                                                  presentationTimeStamp: pts,
                                                                  packetDescriptions: &desc, sampleBufferOut: &sb)
    return st == noErr ? sb : nil
}

// MARK: - Engine

/// Demuxes the file, decodes video with VideoToolbox and feeds the frames and compressed audio to the
/// renderers, which are clocked by a shared AVSampleBufferRenderSynchronizer (audio is the master clock).
final class PlaybackEngine {
    let file: MKVFile
    let videoTrack: MKVTrack?
    let audioTrack: MKVTrack?
    let videoLayer = AVSampleBufferDisplayLayer()
    let audioRenderer = AVSampleBufferAudioRenderer()
    let synchronizer = AVSampleBufferRenderSynchronizer()
    var videoRenderer: AVSampleBufferVideoRenderer { videoLayer.sampleBufferRenderer }

    private let queue = DispatchQueue(label: "player.feed")
    private let reader: MKVReader
    private let videoFormat: CMVideoFormatDescription?
    private let audioFormat: CMAudioFormatDescription?
    private var videoPending = [MKVPacket]()
    private var audioPending = [MKVPacket]()
    private var videoHead = 0, audioHead = 0
    private var eof = false
    private var needKeyframe = true
    private var hideBefore: Int64 = 0
    private var decoder: VTDecompressionSession?
    /// Decoded frames sorted by PTS. The decoder outputs in decode order, so a frame is only handed to the
    /// renderer once `reorderDepth` later-decoded frames are queued behind it.
    private var decoded = [(image: CVImageBuffer, pts: CMTime, duration: CMTime)]()
    private var reorderDepth = 4
    private var lastQueuedPts: CMTime?
    private var decodedFormat: CMVideoFormatDescription?
    private let audioRate: Int64
    private let audioFramesPerPacket: Int64
    /// PTS of the next audio packet in samples; nil until the first packet after a start or seek.
    private var audioNextSample: Int64?
    private(set) var lastPts: Int64 = 0
    private(set) var isPlaying = false
    /// Target of the newest seek until `queue` has carried it out (main thread only). Reported as the
    /// current time meanwhile, so relative seeks and the timeline build on the new position.
    private var pendingSeek: Double?
    private var seekGeneration = 0

    var duration: Double {
        file.duration > 0 ? file.duration : Double(lastPts) / 1e9
    }
    var currentTime: Double { pendingSeek ?? max(0, CMTimeGetSeconds(synchronizer.currentTime())) }
    /// Polled from the 30 Hz UI tick, so main must only wait for `queue` near the end: during a seek `queue`
    /// is busy refilling the renderers and the wait stalled the UI 100-250 ms. While a seek is pending,
    /// `currentTime` is its target, which can lie past the stale `lastPts`, hence the `pendingSeek` test.
    var reachedEnd: Bool {
        pendingSeek == nil && currentTime * 1e9 >= Double(lastPts) && queue.sync { eof }
    }

    init(file: MKVFile) {
        self.file = file
        videoTrack = file.tracks.first { $0.type == MKVTrack.typeVideo && makeVideoFormat($0) != nil }
        let audios = file.tracks.filter { $0.type == MKVTrack.typeAudio && makeAudioFormat($0) != nil }
        audioTrack = audios.first { $0.isDefault } ?? audios.first
        videoFormat = videoTrack.flatMap(makeVideoFormat)
        audioFormat = audioTrack.flatMap(makeAudioFormat)
        let asbd = audioFormat.flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee }
        audioRate = Int64(asbd?.mSampleRate ?? 0)
        audioFramesPerPacket = Int64(asbd?.mFramesPerPacket ?? 0)
        reader = MKVReader(file: file, tracks: Set([videoTrack?.number, audioTrack?.number].compactMap { $0 }))

        videoLayer.videoGravity = .resizeAspect
        videoLayer.backgroundColor = CGColor.black
        synchronizer.addRenderer(videoLayer)
        if audioFormat != nil { synchronizer.addRenderer(audioRenderer) }
    }

    /// Starts playback, at `seconds` if given (same frame-accurate positioning as `seek`).
    func start(at seconds: Double = 0) {
        let target = clampedTarget(seconds)
        let first: Int64 = queue.sync {
            if target > 0 {
                reposition(to: target)
                return target
            }
            feedAll()
            let v = videoPending.first?.pts, a = audioPending.first?.pts
            return min(v ?? 0, a ?? 0)
        }
        requestData()
        isPlaying = true
        synchronizer.setRate(1, time: cmTime(first))
    }

    func togglePause() { setPlaying(!isPlaying) }

    func setPlaying(_ play: Bool) {
        isPlaying = play
        queue.async { [self] in synchronizer.rate = play ? 1 : 0 }     // ordered after in-flight seeks
    }

    var volume: Float {
        get { audioRenderer.volume }
        set { audioRenderer.volume = max(0, min(1, newValue)) }
    }

    /// Seeks to `seconds`: decoding restarts at the preceding keyframe, and frames before the
    /// target are decoded but not displayed, so the jump is frame-accurate.
    /// The synchronizer is only driven from `queue`: setting its rate from main while an earlier seek is
    /// mid-flush (rapid seek keys) can leave it at rate 1 with a clock that never advances.
    func seek(to seconds: Double) {
        let target = clampedTarget(seconds)
        let resume = isPlaying
        seekGeneration += 1
        let generation = seekGeneration
        pendingSeek = Double(target) / 1e9
        queue.async { [self] in
            synchronizer.setRate(0, time: cmTime(target))
            reposition(to: target)
            requestData()
            synchronizer.setRate(resume ? 1 : 0, time: cmTime(target))
            DispatchQueue.main.async { if self.seekGeneration == generation { self.pendingSeek = nil } }
        }
    }

    private func clampedTarget(_ seconds: Double) -> Int64 {
        Int64(max(0, min(seconds, max(duration - 0.5, 0))) * 1e9)
    }

    /// Drops everything queued and refills from the keyframe before `target` (runs on `queue`).
    private func reposition(to target: Int64) {
        videoRenderer.flush()
        audioRenderer.flush()
        videoPending.removeAll(); videoHead = 0
        audioPending.removeAll(); audioHead = 0
        flushDecoder()
        audioNextSample = nil
        eof = false
        needKeyframe = true
        hideBefore = target
        reader.seek(to: target, track: videoTrack?.number ?? audioTrack?.number ?? 0)
        feedAll()
    }

    private func requestData() {
        if videoFormat != nil {
            videoRenderer.stopRequestingMediaData()
            videoRenderer.requestMediaDataWhenReady(on: queue) { [weak self] in self?.feedAll() }
        }
        if audioFormat != nil {
            audioRenderer.stopRequestingMediaData()
            audioRenderer.requestMediaDataWhenReady(on: queue) { [weak self] in self?.feedAll() }
        }
    }

    // MARK: Feeding (runs on `queue`)

    private func feedAll() {
        if videoFormat != nil {
            while videoRenderer.isReadyForMoreMediaData {
                if decoded.count > reorderDepth { enqueue(decoded.removeFirst()); continue }
                guard let p = nextPacket(video: true) else {
                    if eof { while !decoded.isEmpty { enqueue(decoded.removeFirst()) } }    // nothing left to reorder
                    break
                }
                if needKeyframe {
                    guard p.keyframe else { continue }
                    needKeyframe = false
                }
                decode(p)
            }
        }
        if let fmt = audioFormat {
            while audioRenderer.isReadyForMoreMediaData, let p = nextPacket(video: false) {
                // drop audio that precedes the seek target
                if p.pts + audioFrameDuration < hideBefore { continue }
                if let sb = makeAudioSample(p, format: fmt, pts: audioTime(of: p)) { audioRenderer.enqueue(sb) }
            }
        }
    }

    // MARK: Video decoding (runs on `queue`)

    // We decode with our own VTDecompressionSession and enqueue finished frames rather than letting the
    // renderer decode: it decodes just in time and, on long-GOP HEVC with B-pyramids, misses display
    // deadlines (several dropped frames per second in full screen) even though the feed is seconds ahead.

    private func decode(_ p: MKVPacket) {
        guard let fmt = videoFormat,
              let sample = makeVideoSample(p, format: fmt, frameDuration: videoTrack?.defaultDuration ?? 0) else { return }
        if decoder == nil {
            VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: fmt, decoderSpecification: nil,
                                         imageBufferAttributes: nil, outputCallback: nil, decompressionSessionOut: &decoder)
        }
        guard let session = decoder else { return }
        // Synchronous: the handler runs on `queue` before this returns.
        let st = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [],
                                                   infoFlagsOut: nil) { [self] status, _, image, pts, duration in
            // Errors are expected for leading frames whose references precede a seek point; they're hidden anyway.
            guard status == noErr, let image else { return }
            received(image, pts: pts, duration: duration)
        }
        if st == kVTInvalidSessionErr {         // e.g. after sleep or a GPU switch: start again at the next keyframe
            VTDecompressionSessionInvalidate(session)
            decoder = nil
            needKeyframe = true
        }
    }

    private func received(_ image: CVImageBuffer, pts: CMTime, duration: CMTime) {
        if let last = lastQueuedPts, CMTimeCompare(pts, last) <= 0 {
            // A later frame was already handed over, so this one can't be shown: hold more back from now on.
            if CMTimeCompare(pts, cmTime(hideBefore)) >= 0 { reorderDepth = min(reorderDepth + 1, 16) }
            return
        }
        let i = decoded.firstIndex { CMTimeCompare($0.pts, pts) > 0 } ?? decoded.count
        decoded.insert((image, pts, duration), at: i)
    }

    private func enqueue(_ frame: (image: CVImageBuffer, pts: CMTime, duration: CMTime)) {
        lastQueuedPts = frame.pts
        guard CMTimeCompare(frame.pts, cmTime(hideBefore)) >= 0 else { return }
        if decodedFormat.map({ !CMVideoFormatDescriptionMatchesImageBuffer($0, imageBuffer: frame.image) }) ?? true {
            decodedFormat = nil
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: frame.image,
                                                         formatDescriptionOut: &decodedFormat)
        }
        if let fmt = decodedFormat, let sb = makeImageSample(frame.image, format: fmt, pts: frame.pts, duration: frame.duration) {
            videoRenderer.enqueue(sb)
        }
    }

    /// Seek: drop the held-back frames. The session is kept; decoding restarts at a keyframe.
    private func flushDecoder() {
        decoded.removeAll()
        lastQueuedPts = nil
    }

    // MARK: Audio timing

    private var audioFrameDuration: Int64 {
        audioRate > 0 ? audioFramesPerPacket * 1_000_000_000 / audioRate : 0
    }

    /// Matroska rounds timestamps to its TimecodeScale (usually 1 ms) but an AAC frame lasts 21.33 ms, so
    /// unlaced audio has sub-millisecond gaps and overlaps between packets. The renderer honours them
    /// exactly (inserting silence or trimming), which crackles. So count samples from the first packet and
    /// only resync to the container on a real discontinuity, i.e. when it's off by more than half a frame.
    private func audioTime(of p: MKVPacket) -> CMTime {
        guard audioRate > 0, audioFramesPerPacket > 0 else { return cmTime(p.pts) }
        let container = (p.pts * audioRate + 500_000_000) / 1_000_000_000
        var sample = audioNextSample ?? container
        if abs(sample - container) > audioFramesPerPacket / 2 { sample = container }
        audioNextSample = sample + audioFramesPerPacket
        return CMTime(value: sample, timescale: CMTimeScale(audioRate))
    }

    /// Next packet for one stream; packets for the other stream are queued (bounded) along the way.
    private func nextPacket(video: Bool) -> MKVPacket? {
        if video, videoHead < videoPending.count {
            defer { videoHead += 1; compact() }
            return videoPending[videoHead]
        }
        if !video, audioHead < audioPending.count {
            defer { audioHead += 1; compact() }
            return audioPending[audioHead]
        }
        let wanted = video ? videoTrack?.number : audioTrack?.number
        while !eof {
            let otherBacklog = video ? audioPending.count - audioHead : videoPending.count - videoHead
            if otherBacklog > 1500 { return nil }       // wait for the other renderer to catch up
            guard let p = reader.next() else { eof = true; break }
            lastPts = max(lastPts, p.pts)
            if p.track == wanted { return p }
            if p.track == videoTrack?.number { videoPending.append(p) }
            else if p.track == audioTrack?.number { audioPending.append(p) }
        }
        if eof {
            if video { videoRenderer.stopRequestingMediaData() } else { audioRenderer.stopRequestingMediaData() }
        }
        return nil
    }

    private func compact() {
        if videoHead > 512 { videoPending.removeFirst(videoHead); videoHead = 0 }
        if audioHead > 512 { audioPending.removeFirst(audioHead); audioHead = 0 }
    }
}
