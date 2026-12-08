import AVFoundation

/// scrcpy raw audio: [4 B codec id] then 12-byte headers + PCM s16le, 48 kHz, stereo, interleaved.
/// Plays through AVAudioEngine with a small prebuffer and a latency cap.
final class AudioPlayer {
    static let rawCodec: UInt32 = 0x0072_6177 // "\0raw"

    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
    private let lock = NSLock()
    private var queued = 0 // frames scheduled but not played yet

    // ponytail: fixed prebuffer + drop-when-late; real jitter buffer only if Wi-Fi audio stutters.
    private static let startFrames = 2_400 // 50 ms before first play
    private static let maxFrames = 9_600   // 200 ms behind → drop packets to catch up

    var muted = false { didSet { node.volume = muted ? 0 : 1 } }

    init() throws {
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        try engine.start()
    }

    /// Blocks reading the audio socket until it closes.
    func run(fd: Int32) {
        while let h = readFully(fd, 12), let pkt = readFully(fd, Int(be32(h, 8))) {
            if be64(h, 0) & (1 << 62) == 0 { play(pkt) } // skip config packets
        }
    }

    func stop() { engine.stop() }

    private func play(_ pcm: [UInt8]) {
        let frames = pcm.count / 4
        guard frames > 0 else { return }
        lock.lock()
        let behind = queued
        lock.unlock()
        if behind > Self.maxFrames { return }

        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return }
        buf.frameLength = AVAudioFrameCount(frames)
        let left = buf.floatChannelData![0], right = buf.floatChannelData![1]
        pcm.withUnsafeBytes { raw in
            for i in 0..<frames {
                left[i] = Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 4, as: Int16.self))) / 32768
                right[i] = Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 4 + 2, as: Int16.self))) / 32768
            }
        }

        lock.lock()
        queued += frames
        let total = queued
        lock.unlock()
        node.scheduleBuffer(buf) { [weak self] in
            guard let self else { return }
            lock.lock(); queued -= frames; lock.unlock()
        }
        if !node.isPlaying, total >= Self.startFrames { node.play() }
    }
}
