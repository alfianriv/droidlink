import Darwin
import Foundation

/// scrcpy 5.x video socket:
/// [1 B dummy][64 B device name][4 B codec id], then 12-byte headers, each either
///   session (MSB=1): [flags u32][width u32][height u32]        — on start / rotation / resize
///   media   (MSB=0): [pts|flags u64][size u32] + size bytes Annex-B (bit62 = config, bit61 = key)
final class VideoStream {
    static let h264: UInt32 = 0x6832_3634 // "h264"
    static let h265: UInt32 = 0x6832_3635 // "h265"

    let fd: Int32

    private init(fd: Int32) { self.fd = fd }

    /// adb forward accepts TCP before the server listens, so only the dummy byte proves it's alive.
    static func connect(to server: ScrcpyServer) throws -> VideoStream {
        for _ in 0..<100 {
            if let fd = connectOnce() { return VideoStream(fd: fd) }
            guard server.isRunning else { throw DLError("scrcpy-server exited early (see terminal log)") }
            usleep(100_000)
        }
        throw DLError("Could not connect to scrcpy-server")
    }

    private static func connectOnce() -> Int32? {
        guard let fd = tcpConnect() else { return nil }
        var dummy: UInt8 = 0
        if Darwin.read(fd, &dummy, 1) == 1 { return fd }
        Darwin.close(fd)
        return nil
    }

    func readHeader() throws -> (deviceName: String, codecId: UInt32) {
        guard let meta = readFully(fd, 64), let cid = readFully(fd, 4) else { throw DLError("No stream header") }
        let codecId = be32(cid, 0)
        switch codecId {
        case 0: throw DLError("Device disabled the video stream")
        case 1: throw DLError("scrcpy-server configuration error (see terminal log)")
        default: return (String(decoding: meta.prefix { $0 != 0 }, as: UTF8.self), codecId)
        }
    }

    /// Blocks until the stream ends (phone unplugged, server killed, socket closed).
    func run(onSession: (Int, Int) -> Void, onConfig: (Data) -> Void, onFrame: (Data) -> Void) {
        while let h = readFully(fd, 12) {
            if h[0] & 0x80 != 0 {
                onSession(Int(be32(h, 4)), Int(be32(h, 8)))
                continue
            }
            let ptsFlags = be64(h, 0)
            guard let pkt = readFully(fd, Int(be32(h, 8))) else { return }
            if ptsFlags & (1 << 62) != 0 { onConfig(Data(pkt)) } else { onFrame(Data(pkt)) }
        }
    }

    func close() { Darwin.close(fd) }

}

// MARK: socket helpers (shared with Control)

func tcpConnect() -> Int32? {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = ScrcpyServer.port.bigEndian
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    let rc = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    if rc == 0 { return fd }
    Darwin.close(fd)
    return nil
}

/// Second/third socket on the same forward (audio, control); only the first one gets a dummy byte.
func connectSocket() throws -> Int32 {
    for _ in 0..<20 {
        if let fd = tcpConnect() { return fd }
        usleep(100_000)
    }
    throw DLError("Could not open socket to scrcpy-server")
}

func readFully(_ fd: Int32, _ n: Int) -> [UInt8]? {
    if n == 0 { return [] }
    var buf = [UInt8](repeating: 0, count: n)
    var got = 0
    while got < n {
        let r = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress! + got, n - got) }
        if r <= 0 { return nil }
        got += r
    }
    return buf
}

func writeAll(_ fd: Int32, _ bytes: [UInt8]) {
    var sent = 0
    while sent < bytes.count {
        let r = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + sent, bytes.count - sent) }
        if r <= 0 { return } // socket closed; the video loop will notice and end the session
        sent += r
    }
}

func be32(_ b: [UInt8], _ o: Int) -> UInt32 { b[o..<o + 4].reduce(0) { $0 << 8 | UInt32($1) } }
func be64(_ b: [UInt8], _ o: Int) -> UInt64 { b[o..<o + 8].reduce(0) { $0 << 8 | UInt64($1) } }
