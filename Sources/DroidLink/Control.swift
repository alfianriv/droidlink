import Darwin
import Foundation

/// scrcpy 5.x control socket (client → device messages, device → client clipboard).
/// Wire format mirrors server/.../control/ControlMessageReader.java and DeviceMessageWriter.java.
final class Control {
    enum Action: UInt8 { case down = 0, up = 1, move = 2 }

    // Android KeyEvent keycodes
    static let home: Int32 = 3, back: Int32 = 4, power: Int32 = 26, appSwitch: Int32 = 187

    private let fd: Int32
    private let lock = NSLock()
    private var size = (w: 0, h: 0)

    private init(fd: Int32) { self.fd = fd }

    static func connect() throws -> Control { Control(fd: try connectSocket()) }

    /// Current video size. Events must carry it exactly, or the server drops them (rotation guard).
    var videoSize: (w: Int, h: Int) {
        get { lock.lock(); defer { lock.unlock() }; return size }
        set { lock.lock(); size = newValue; lock.unlock() }
    }

    // MARK: client → device

    func touch(_ action: Action, x: Int, y: Int) {
        let s = videoSize
        var m = Msg(2)
        m.u8(action.rawValue)
        m.i64(-2) // POINTER_ID_GENERIC_FINGER: plain touchscreen tap/drag
        m.position(x, y, s)
        m.u16(action == .up ? 0 : 0xFFFF) // pressure
        m.i32(0); m.i32(0) // actionButton, buttons
        send(m)
    }

    /// dx/dy in "wheel notches"; server range is [-16, 16].
    func scroll(x: Int, y: Int, dx: Double, dy: Double) {
        func fixed(_ v: Double) -> UInt16 { UInt16(bitPattern: Int16(max(-1, min(1, v / 16)) * 32767)) }
        var m = Msg(3)
        m.position(x, y, videoSize)
        m.u16(fixed(dx)); m.u16(fixed(dy))
        m.i32(0)
        send(m)
    }

    func key(_ action: Action, _ keycode: Int32, repeat count: Int32 = 0, meta: Int32 = 0) {
        var m = Msg(0)
        m.u8(action.rawValue)
        m.i32(keycode); m.i32(count); m.i32(meta)
        send(m)
    }

    func press(_ keycode: Int32, meta: Int32 = 0) {
        key(.down, keycode, meta: meta)
        key(.up, keycode, meta: meta)
    }

    /// Ctrl+<key> on the phone (Android's select-all / undo live on Ctrl, not ⌘).
    func ctrl(_ keycode: Int32) { press(keycode, meta: 0x3000) } // META_CTRL_ON | META_CTRL_LEFT_ON

    func text(_ s: String) {
        var m = Msg(1)
        m.string(String(s.prefix(300))) // server limit
        send(m)
    }

    /// Back, or wake the screen if it's off.
    /// Physical screen off/on while mirroring continues (Stealth Dim).
    func setDisplayPower(_ on: Bool) {
        var m = Msg(10)
        m.u8(on ? 1 : 0)
        send(m)
    }

    func backOrScreenOn() {
        for a: Action in [.down, .up] {
            var m = Msg(4)
            m.u8(a.rawValue)
            send(m)
        }
    }

    /// paste=true also presses PASTE on the device.
    func setClipboard(_ s: String, paste: Bool) {
        guard s.utf8.count <= 262_130 else { return } // server message cap (256 KiB); skip huge copies
        var m = Msg(9)
        m.i64(0) // sequence 0 = no ack wanted
        m.u8(paste ? 1 : 0)
        m.string(s)
        send(m)
    }

    /// copyKey: 0 none, 1 COPY, 2 CUT (pressed on device first; the result comes back as a clipboard message).
    func getClipboard(copyKey: UInt8) {
        var m = Msg(8)
        m.u8(copyKey)
        send(m)
    }

    // MARK: device → client

    /// Blocks until the socket closes. Device clipboard changes arrive automatically (clipboard_autosync).
    func readDeviceMessages(onClipboard: (String) -> Void) {
        while let type = readFully(fd, 1)?.first {
            switch type {
            case 0: // clipboard
                guard let len = readFully(fd, 4), let text = readFully(fd, Int(be32(len, 0))) else { return }
                onClipboard(String(decoding: text, as: UTF8.self))
            case 1: // ack clipboard
                guard readFully(fd, 8) != nil else { return }
            case 2: // uhid output (unused)
                guard let h = readFully(fd, 4), readFully(fd, Int(be32([0, 0] + h[2..<4], 0))) != nil else { return }
            default:
                print("✗ unknown device message \(type)")
                return
            }
        }
    }

    func close() { Darwin.close(fd) }

    private func send(_ m: Msg) {
        lock.lock(); defer { lock.unlock() }
        writeAll(fd, m.bytes)
    }
}

/// Big-endian message builder.
private struct Msg {
    var bytes: [UInt8]
    init(_ type: UInt8) { bytes = [type] }
    mutating func u8(_ v: UInt8) { bytes.append(v) }
    mutating func u16(_ v: UInt16) { withUnsafeBytes(of: v.bigEndian) { bytes += $0 } }
    mutating func i32(_ v: Int32) { withUnsafeBytes(of: v.bigEndian) { bytes += $0 } }
    mutating func i64(_ v: Int64) { withUnsafeBytes(of: v.bigEndian) { bytes += $0 } }
    mutating func string(_ s: String) {
        let utf8 = Array(s.utf8)
        i32(Int32(utf8.count))
        bytes += utf8
    }
    mutating func position(_ x: Int, _ y: Int, _ size: (w: Int, h: Int)) {
        i32(Int32(x)); i32(Int32(y))
        u16(UInt16(size.w)); u16(UInt16(size.h))
    }
}
