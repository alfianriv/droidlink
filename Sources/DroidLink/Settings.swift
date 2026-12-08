import SwiftUI

/// User settings in UserDefaults. Video/audio/phone ones are scrcpy-server options → apply on (re)connect.
enum Settings {
    static let defaults: [String: Any] = [
        "codec": "h265", "maxFps": 60, "bitrateMbps": 8, "maxSize": 0,
        "audio": true, "audioDup": false,
        "screenOffOnConnect": false, "stayAwake": true,
        "scrollPointsPerNotch": 12.0,
    ]

    static func register() { UserDefaults.standard.register(defaults: defaults) }

    private static var d: UserDefaults { .standard }
    static var codec: String { d.string(forKey: "codec") ?? "h265" }
    static var audio: Bool { d.bool(forKey: "audio") }
    static var screenOffOnConnect: Bool { d.bool(forKey: "screenOffOnConnect") }
    static var scrollPointsPerNotch: Double { max(1, d.double(forKey: "scrollPointsPerNotch")) }

    /// scrcpy-server key=value options. `audio` is passed in so the caller reads it exactly once
    /// (it also decides whether a third socket gets opened).
    static func serverOptions(audio: Bool) -> [String] {
        var opts = [
            "video_codec=\(codec)",
            "max_fps=\(d.integer(forKey: "maxFps"))",
            "video_bit_rate=\(d.integer(forKey: "bitrateMbps") * 1_000_000)",
            "max_size=\(d.integer(forKey: "maxSize"))", // 0 = native
            "stay_awake=\(d.bool(forKey: "stayAwake"))",
            "audio=\(audio)",
        ]
        if audio {
            opts += ["audio_codec=raw", "audio_dup=\(d.bool(forKey: "audioDup"))"]
        }
        return opts
    }
}

struct SettingsView: View {
    @AppStorage("codec") private var codec = "h265"
    @AppStorage("maxFps") private var maxFps = 60
    @AppStorage("bitrateMbps") private var bitrate = 8
    @AppStorage("maxSize") private var maxSize = 0
    @AppStorage("audio") private var audio = true
    @AppStorage("audioDup") private var audioDup = false
    @AppStorage("screenOffOnConnect") private var screenOff = false
    @AppStorage("stayAwake") private var stayAwake = true
    @AppStorage("scrollPointsPerNotch") private var scroll = 12.0

    let reconnect: () -> Void

    init(reconnect: @escaping () -> Void) { self.reconnect = reconnect }

    var body: some View {
        Form {
            Section("Video") {
                Picker("Codec", selection: $codec) {
                    Text("H.265 — sharper at the same bitrate").tag("h265")
                    Text("H.264 — most compatible").tag("h264")
                }
                Picker("Max frame rate", selection: $maxFps) {
                    ForEach([30, 60, 120], id: \.self) { Text("\($0) fps").tag($0) }
                }
                Picker("Bitrate", selection: $bitrate) {
                    ForEach([4, 8, 16, 24], id: \.self) { Text("\($0) Mbps").tag($0) }
                }
                Picker("Resolution", selection: $maxSize) {
                    Text("Native").tag(0)
                    Text("1920 px").tag(1920)
                    Text("1280 px").tag(1280)
                }
            }
            Section("Audio") {
                Toggle("Play phone audio on the Mac", isOn: $audio)
                Toggle("Keep playing on the phone too (Android 13+)", isOn: $audioDup).disabled(!audio)
            }
            Section("Phone") {
                Toggle("Turn phone screen off when connected", isOn: $screenOff)
                Toggle("Keep phone awake while plugged in", isOn: $stayAwake)
            }
            Section("Input") {
                // Higher points-per-notch = slower scrolling.
                Slider(value: $scroll, in: 4...40) {
                    Text("Trackpad scroll")
                } minimumValueLabel: { Text("Fast") } maximumValueLabel: { Text("Slow") }
            }
            Section {
                HStack {
                    Text("Video, audio and phone changes apply on reconnect.")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Reconnect Now", action: reconnect)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
    }
}
