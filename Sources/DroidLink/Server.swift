import Foundation

struct NoDeviceError: Error {}

struct DLError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

@discardableResult
func sh(_ cmd: [String]) throws -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    p.arguments = cmd
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    try p.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    let out = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    guard p.terminationStatus == 0 else { throw DLError("\(cmd.joined(separator: " ")) failed:\n\(out)") }
    return out
}

/// stdout only, binary-safe (screenshots). stderr is used for the error message.
func shData(_ cmd: [String]) throws -> Data {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    p.arguments = cmd
    let out = Pipe(), err = Pipe()
    p.standardOutput = out
    p.standardError = err
    try p.run()
    let data = out.fileHandleForReading.readDataToEndOfFile()
    let errText = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    p.waitUntilExit()
    guard p.terminationStatus == 0 else { throw DLError("\(cmd.joined(separator: " ")) failed:\n\(errText)") }
    return data
}

/// External tools. Release builds carry them in DroidLink.app/Contents/Resources; `swift run` falls back
/// to Homebrew / the Android SDK. Absolute paths only: apps opened from Finder get a bare PATH.
enum Tools {
    static let adb: String = {
        let candidates = [
            Bundle.main.path(forResource: "adb", ofType: nil),
            ProcessInfo.processInfo.environment["ADB"],
            "/opt/homebrew/bin/adb", "/usr/local/bin/adb",
            NSHomeDirectory() + "/Library/Android/sdk/platform-tools/adb",
        ]
        return candidates.compactMap { $0 }.first { FileManager.default.isExecutableFile(atPath: $0) } ?? "adb"
    }()

    /// The jar and its exact version (the server refuses to start on a mismatch).
    static func scrcpyServer() throws -> (jar: String, version: String) {
        let env = ProcessInfo.processInfo.environment
        if let jar = env["SCRCPY_SERVER_PATH"], let version = env["SCRCPY_VERSION"] { return (jar, version) }
        if let jar = Bundle.main.path(forResource: "scrcpy-server", ofType: nil),
           let file = Bundle.main.path(forResource: "scrcpy-version", ofType: nil),
           let version = try? String(contentsOfFile: file, encoding: .utf8) {
            return (jar, version.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        for prefix in ["/opt/homebrew", "/usr/local"] {
            let jar = prefix + "/share/scrcpy/scrcpy-server"
            guard FileManager.default.fileExists(atPath: jar) else { continue }
            // "scrcpy 5.0.1 <https://...>" → "5.0.1"
            let out = try sh([prefix + "/bin/scrcpy", "--version"])
            return (jar, String(out.split(separator: "\n")[0].split(separator: " ")[1]))
        }
        throw DLError("scrcpy-server not found.\nRun: brew install scrcpy")
    }
}

/// One scrcpy-server run on the device plus the adb forward tunnel to it.
// ponytail: server jar + adb come from Homebrew; bundle them before distribution (F6).
final class ScrcpyServer {
    static let port: UInt16 = 27183

    let serial: String
    let isWiFi: Bool
    /// Audio forwarding for this session (Settings snapshot): the server opens an audio socket only if true.
    let audio = Settings.audio
    /// Hardware serial: same over USB and Wi-Fi (adb serials differ), so per-phone settings key on it.
    let deviceId: String
    private let adb: [String]
    private let process = Process()

    init() throws {
        let env = ProcessInfo.processInfo.environment
        let (jar, version) = try Tools.scrcpyServer()
        guard let major = Int(version.split(separator: ".")[0]), major >= 5 else {
            throw DLError("scrcpy \(version) is too old (need 5.x)\nRun: brew upgrade scrcpy")
        }

        let devices = try Self.devices()
        // USB first: lower latency, and it's what the user just plugged in.
        guard let serial = env["ANDROID_SERIAL"] ?? devices.first(where: { !Self.isWiFi($0) }) ?? devices.first else {
            throw NoDeviceError()
        }
        self.serial = serial
        isWiFi = Self.isWiFi(serial)
        let adb = [Tools.adb, "-s", serial] // local: self isn't fully initialized yet
        self.adb = adb
        deviceId = (try? sh(adb + ["shell", "getprop", "ro.serialno"])).flatMap { $0.isEmpty ? nil : $0 } ?? serial

        try sh(adb + ["push", jar, "/data/local/tmp/scrcpy-server.jar"])
        let scid = String(format: "%08x", UInt32.random(in: 0..<0x7fff_ffff))
        try sh(adb + ["forward", "tcp:\(Self.port)", "localabstract:scrcpy_\(scid)"])

        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = adb + [
            "shell", "CLASSPATH=/data/local/tmp/scrcpy-server.jar", "app_process", "/",
            "com.genymobile.scrcpy.Server", version,
            "scid=\(scid)", "tunnel_forward=true",
            "log_level=\(env["LOG_LEVEL"] ?? "info")",
        ] + Settings.serverOptions(audio: audio)
        try process.run() // server logs go to the launching terminal
    }

    /// Authorized devices (skips "unauthorized" / "offline").
    static func devices() throws -> [String] {
        try sh([Tools.adb, "devices"]).split(separator: "\n").dropFirst().compactMap { line -> String? in
            let cols = line.split(separator: "\t")
            return cols.count == 2 && cols[1] == "device" ? String(cols[0]) : nil
        }
    }

    /// Wi-Fi serials are `ip:port` or mDNS names like `adb-XXXX-yyy._adb-tls-connect._tcp`.
    static func isWiFi(_ serial: String) -> Bool { serial.contains(":") || serial.contains("._adb-tls-") }

    var isRunning: Bool { process.isRunning }

    @discardableResult
    func run(_ args: [String]) throws -> String { try sh(adb + args) }

    func screenshotPNG() throws -> Data { try shData(adb + ["exec-out", "screencap", "-p"]) }

    /// Only true when the keyguard is confirmed showing — never type a PIN into an unlocked phone.
    // ponytail: dumpsys field names vary by Android version; unknown format → "not locked" (safe side).
    func isLocked() -> Bool {
        let out = (try? sh(adb + ["shell", "dumpsys", "window"])) ?? ""
        return ["KeyguardShowing=true", "mShowingLockscreen=true", "mDreamingLockscreen=true"].contains { out.contains($0) }
    }

    func stop() {
        if process.isRunning { process.terminate() }
        _ = try? sh(adb + ["forward", "--remove", "tcp:\(Self.port)"])
    }
}
