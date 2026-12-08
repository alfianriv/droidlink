import AVFoundation

/// Annex-B packets from MediaCodec → CMSampleBuffers → AVSampleBufferVideoRenderer (decode + display).
// ponytail: renderer decodes for us; switch to VTDecompressionSession only if latency or frame access (OCR) demands it.
final class VideoSink {
    private let renderer: AVSampleBufferVideoRenderer
    private let hevc: Bool
    private var format: CMVideoFormatDescription?

    init(renderer: AVSampleBufferVideoRenderer, hevc: Bool) {
        self.renderer = renderer
        self.hevc = hevc
    }

    /// Config packet = parameter sets (VPS/SPS/PPS or SPS/PPS). Arrives on start and on every encoder reset.
    func config(_ packet: Data) {
        let sets = nalUnits(packet).filter { nal in
            guard let h = nal.first else { return false }
            return hevc ? (32...34).contains((h >> 1) & 0x3F) : [7, 8].contains(h & 0x1F)
        }
        format = makeFormat(sets)
        renderer.flush()
    }

    func frame(_ packet: Data) {
        guard let format, let sample = makeSample(packet, format: format) else { return }
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding { renderer.flush() }
        renderer.enqueue(sample)
    }

    private func makeFormat(_ sets: [Data]) -> CMVideoFormatDescription? {
        guard !sets.isEmpty else { return nil }
        let bufs = sets.map { d -> UnsafeMutablePointer<UInt8> in
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: d.count)
            d.copyBytes(to: p, count: d.count)
            return p
        }
        defer { bufs.forEach { $0.deallocate() } }
        let ptrs = bufs.map { UnsafePointer($0) }
        let sizes = sets.map(\.count)
        var fmt: CMVideoFormatDescription?
        let status = hevc
            ? CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: nil, parameterSetCount: sets.count, parameterSetPointers: ptrs,
                parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &fmt)
            : CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: nil, parameterSetCount: sets.count, parameterSetPointers: ptrs,
                parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &fmt)
        if status != noErr { print("✗ format description error \(status)") }
        return fmt
    }

    private func makeSample(_ annexB: Data, format: CMVideoFormatDescription) -> CMSampleBuffer? {
        // Annex-B start codes → 4-byte big-endian lengths (what CoreMedia expects).
        var avcc = Data(capacity: annexB.count + 16)
        for nal in nalUnits(annexB) where !nal.isEmpty {
            var len = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: &len) { avcc.append(contentsOf: $0) }
            avcc.append(nal)
        }

        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: avcc.count, blockAllocator: nil,
            customBlockSource: nil, offsetToData: 0, dataLength: avcc.count,
            flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr, let block
        else { return nil }
        avcc.withUnsafeBytes {
            _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block,
                                              offsetIntoDestination: 0, dataLength: avcc.count)
        }

        var sample: CMSampleBuffer?
        var size = avcc.count
        guard CMSampleBufferCreateReady(
            allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
            sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1,
            sampleSizeArray: &size, sampleBufferOut: &sample) == noErr, let sample
        else { return nil }

        // No timestamps: show each frame the moment it's decoded (lowest latency).
        if let atts = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(atts) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(atts, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict,
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }
}

/// Split an Annex-B buffer on 00 00 01 / 00 00 00 01 start codes; returns NAL payloads without start codes.
func nalUnits(_ data: Data) -> [Data] {
    let b = [UInt8](data)
    var starts: [(code: Int, payload: Int)] = []
    var i = 0
    while i + 2 < b.count {
        if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 {
            starts.append((i > 0 && b[i - 1] == 0 ? i - 1 : i, i + 3))
            i += 3
        } else {
            i += 1
        }
    }
    return starts.indices.map { k in
        let end = k + 1 < starts.count ? starts[k + 1].code : b.count
        return Data(b[starts[k].payload..<end])
    }
}
