import AppKit
import CoreImage

/// Android 11+ "Wireless debugging → Pair device with QR code".
/// We show `WIFI:T:ADB;S:<name>;P:<password>;;`; the phone scans it and advertises `_adb-tls-pairing._tcp`
/// under <name>. adb's own mDNS finds it (`adb mdns services`), so no Bonjour code or entitlements here.
enum WifiPairing {
    struct Service { let name: String, type: String, address: String }

    static func newCredentials() -> (name: String, password: String) {
        let chars = Array("abcdefghijkmnpqrstuvwxyz23456789")
        func random(_ n: Int) -> String { String((0..<n).map { _ in chars.randomElement()! }) }
        return ("droidlink-" + random(6), random(10))
    }

    static func qrPayload(name: String, password: String) -> String { "WIFI:T:ADB;S:\(name);P:\(password);;" }

    /// Lines look like: `adb-R5CT…-xYz  _adb-tls-connect._tcp  192.168.1.5:37123`
    static func services() -> [Service] {
        guard let out = try? sh([Tools.adb, "mdns", "services"]) else { return [] }
        return out.split(separator: "\n").compactMap { line in
            let cols = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard cols.count >= 3, let type = cols.first(where: { $0.hasPrefix("_adb-tls-") }) else { return nil }
            return Service(name: cols[0], type: type, address: cols[cols.count - 1])
        }
    }

    /// adb usually auto-connects paired phones it sees over mDNS; connect explicitly in case it didn't.
    static func reconnectKnown() {
        let connected = (try? ScrcpyServer.devices()) ?? []
        for s in services() where s.type.hasPrefix("_adb-tls-connect")
            && !connected.contains(where: { $0 == s.address || $0.hasPrefix(s.name) }) {
            _ = try? sh([Tools.adb, "connect", s.address])
        }
    }

    /// Background thread. Returns true once a phone is usable (any device, or a Wi-Fi one if `wifiOnly`),
    /// pairing it if it scans our QR in the meantime. Returns false if cancelled.
    static func waitForPhone(name: String, password: String, wifiOnly: Bool,
                             cancelled: () -> Bool, status: (String) -> Void) -> Bool {
        var paired = false
        while !cancelled() {
            let devices = (try? ScrcpyServer.devices()) ?? []
            if devices.contains(where: { !wifiOnly || ScrcpyServer.isWiFi($0) }) { return true }

            if !paired, let s = services().first(where: { $0.name == name && $0.type.hasPrefix("_adb-tls-pairing") }) {
                status("Pairing with \(s.address)…")
                let out = (try? sh([Tools.adb, "pair", s.address, password])) ?? ""
                paired = out.contains("Successfully paired")
                status(paired ? "Paired. Connecting…" : "Pairing failed — scan the code again")
            }
            if paired { reconnectKnown() }
            sleep(1)
        }
        return false
    }

    static func qrImage(_ text: String, size: CGFloat) -> NSImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let ci = filter.outputImage else { return nil }
        let scaled = ci.samplingNearest().transformed(
            by: CGAffineTransform(scaleX: size / ci.extent.width, y: size / ci.extent.height))
        let rep = NSCIImageRep(ciImage: scaled)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}

/// "Plug in USB or scan this QR" sheet.
final class PairingSheet: NSWindow {
    private let status = NSTextField(labelWithString: "Waiting for phone…")
    private let onCancel: () -> Void

    init(qr: NSImage?, cancelTitle: String, onCancel: @escaping () -> Void) {
        self.onCancel = onCancel
        super.init(contentRect: NSRect(x: 0, y: 0, width: 360, height: 480),
                   styleMask: [.titled], backing: .buffered, defer: false)

        let title = NSTextField(labelWithString: "Connect your phone")
        title.font = .boldSystemFont(ofSize: 15)
        let image = NSImageView(image: qr ?? NSImage())
        let steps = NSTextField(wrappingLabelWithString: """
            First time? Turn on Developer options: Settings → About phone → Software information → tap "Build number" 7 times.

            USB: Developer options → USB debugging ON, plug in, tap Allow on the phone.

            Wi-Fi (same network as this Mac): Developer options → Wireless debugging → Pair device with QR code → scan this code.
            """)
        steps.preferredMaxLayoutWidth = 300
        status.textColor = .secondaryLabelColor
        let cancel = NSButton(title: cancelTitle, target: nil, action: nil)
        cancel.target = self
        cancel.action = #selector(cancelTapped)

        let stack = NSStackView(views: [title, image, steps, status, cancel])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        contentView = stack
    }

    func setStatus(_ text: String) { status.stringValue = text }

    @objc private func cancelTapped() { onCancel() }
}
