import AppKit
import AVFoundation
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private var window: NSWindow!
    private let view = MirrorView()
    private var server: ScrcpyServer?
    private var stream: VideoStream?
    private var control: Control?
    private var audioFd: Int32?
    private var audio: AudioPlayer?
    private var muted = false
    private var screenOff = false
    private var statusItem: NSStatusItem?
    private var ocrWindow: NSWindow?
    // Subtitle = "<link> · <fps> fps", or a short-lived note (file sent, unlocked, …).
    private var link = ""
    private var fps = 0.0
    private var note: (text: String, until: Date)?
    private var pairing: PairingSheet?
    private var retries = 0

    // Clipboard sync state (main thread only).
    private var pasteboardChange = NSPasteboard.general.changeCount
    private var lastSyncedText: String?

    private var settingsWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Settings.register()
        NSApp.mainMenu = menu()
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 780),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "DroidLink"
        window.subtitle = "Connecting…"
        window.titlebarAppearsTransparent = true
        let blur = NSVisualEffectView()
        blur.material = .underWindowBackground
        blur.blendingMode = .behindWindow
        blur.state = .active
        view.frame = blur.bounds
        view.autoresizingMask = [.width, .height]
        blur.addSubview(view)
        window.contentView = blur
        window.makeFirstResponder(view)
        view.onDropFiles = { [weak self] urls in self?.sendFiles(urls) }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "smartphone", accessibilityDescription: "DroidLink")
            ?? NSImage(systemSymbolName: "iphone", accessibilityDescription: "DroidLink")
        item.menu = statusMenu()
        statusItem = item
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        // Mac → phone clipboard. NSPasteboard has no change notification, so poll its counter.
        // ponytail: 0.5 s poll; fine for a clipboard.
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.macClipboardTick() }
        start()
    }

    private func start() {
        window.subtitle = "Connecting…"
        let renderer = view.display.sampleBufferRenderer
        Thread.detachNewThread { [self] in mirror(renderer) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) { teardown() }

    /// Close everything from the last session. Closing sockets ends the reader threads,
    /// and the server exits and restores the phone screen.
    private func teardown() {
        view.control = nil
        stream?.close(); stream = nil
        if let audioFd { close(audioFd) }; audioFd = nil
        control?.close(); control = nil
        audio?.stop(); audio = nil
        server?.stop(); server = nil
        screenOff = false
    }

    /// Phone unplugged / Wi-Fi dropped / server died: try again; a paired phone continues over Wi-Fi.
    private func sessionEnded() {
        teardown()
        retries += 1
        guard retries <= 5 else { return fail("Lost the phone and couldn't reconnect.") }
        window.subtitle = "Reconnecting…"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.start() }
    }

    /// Background thread: start server, connect, pump packets until the stream ends.
    private func mirror(_ renderer: AVSampleBufferVideoRenderer) {
        do {
            WifiPairing.reconnectKnown() // lets adb see phones paired over Wi-Fi earlier
            let server = try ScrcpyServer()
            self.server = server
            // Order matters: the server accepts video, audio, control, and only then sends the header.
            let stream = try VideoStream.connect(to: server)
            self.stream = stream
            let audioFd = try server.audio ? connectSocket() : nil
            self.audioFd = audioFd
            let control = try Control.connect()
            self.control = control
            let (name, codecId) = try stream.readHeader()
            guard codecId == VideoStream.h265 || codecId == VideoStream.h264 else {
                throw DLError("Unsupported codec 0x\(String(codecId, radix: 16)) — pick H.265 or H.264 in Settings")
            }
            let link = server.isWiFi ? "Wi-Fi" : "USB"
            DispatchQueue.main.async { self.connected(name: name, link: link, control: control) }

            if let audioFd { Thread.detachNewThread { self.playAudio(audioFd) } }
            Thread.detachNewThread {
                control.readDeviceMessages { text in DispatchQueue.main.async { self.deviceClipboard(text) } }
            }

            let sink = VideoSink(renderer: renderer, hevc: codecId == VideoStream.h265)
            var frames = 0
            var tick = Date()
            stream.run(
                onSession: { w, h in
                    control.videoSize = (w, h) // before the window resizes, so clicks map to the new size
                    DispatchQueue.main.async { self.fit(width: w, height: h) }
                },
                onConfig: sink.config,
                onFrame: { packet in
                    sink.frame(packet)
                    frames += 1
                    let dt = Date().timeIntervalSince(tick)
                    if dt >= 1 {
                        let fps = Double(frames) / dt
                        frames = 0
                        tick = Date()
                        DispatchQueue.main.async {
                            self.fps = fps
                            self.refreshSubtitle()
                        }
                    }
                })
            DispatchQueue.main.async { self.sessionEnded() }
        } catch is NoDeviceError {
            DispatchQueue.main.async {
                self.teardown()
                self.showPairing(wifiOnly: false)
            }
        } catch {
            DispatchQueue.main.async {
                // Mid-reconnect hiccups (device still listed but gone) → retry; first-launch errors → report.
                if self.retries > 0 { self.sessionEnded() } else { self.fail("\(error)") }
            }
        }
    }

    /// Audio thread. Video keeps going if the phone can't capture audio.
    private func playAudio(_ fd: Int32) {
        guard let cid = readFully(fd, 4).map({ be32($0, 0) }) else { return }
        guard cid == AudioPlayer.rawCodec else {
            print(cid == 0 ? "• audio unavailable (needs Android 11+)" : "✗ audio error, codec id \(cid)")
            return
        }
        do {
            let player = try AudioPlayer()
            DispatchQueue.main.async {
                player.muted = self.muted
                self.audio = player
            }
            player.run(fd: fd)
        } catch {
            print("✗ audio output: \(error)")
        }
    }

    @objc private func toggleMute(_ item: NSMenuItem) {
        muted.toggle()
        audio?.muted = muted
    }

    /// Stealth Dim: phone screen goes dark, mirroring continues. Restored automatically on quit.
    @objc private func toggleScreen(_ item: NSMenuItem) {
        screenOff.toggle()
        control?.setDisplayPower(!screenOff)
    }

    /// Touch ID → (if the phone is really on its lockscreen) wake, swipe, type the saved PIN.
    @objc private func unlockPhone(_ sender: Any?) {
        guard let server, let control else { return }
        guard let pin = PinStore.load(for: server.deviceId) ?? savePinFromPrompt(server.deviceId) else { return }
        PinStore.authenticate { [self] ok in
            guard ok else { return flash("Unlock cancelled") }
            flash("Unlocking…")
            Thread.detachNewThread { [self] in
                let locked = server.isLocked()
                if locked { control.unlock(pin: pin) }
                DispatchQueue.main.async { self.flash(locked ? "Unlocked" : "Phone isn't on its lockscreen") }
            }
        }
    }

    private func savePinFromPrompt(_ id: String) -> String? {
        guard let pin = PinStore.prompt() else { return nil }
        PinStore.save(pin, for: id)
        return pin
    }

    @objc private func forgetPin(_ sender: Any?) {
        guard let server else { return }
        PinStore.delete(for: server.deviceId)
        flash("Saved PIN removed")
    }

    /// ⌘⇧C: screenshot → Live Text window, all text to the clipboard.
    @objc private func copyScreenText(_ sender: Any?) {
        guard let server else { return }
        flash("Reading screen…")
        let title = window.title
        Thread.detachNewThread { [self] in
            do {
                let png = try server.screenshotPNG()
                Task { @MainActor in
                    self.ocrWindow?.close()
                    self.ocrWindow = await ScreenText.show(png: png, title: "Text — \(title)")
                    self.note = nil
                    self.refreshSubtitle()
                }
            } catch {
                DispatchQueue.main.async { self.flash("Screenshot failed") }
            }
        }
    }

    /// Drop on the mirror: APK → install, anything else → /sdcard/Download.
    private func sendFiles(_ urls: [URL]) {
        guard let server else { return }
        flash("Sending \(urls.count) file(s)…", seconds: 3600)
        Thread.detachNewThread { [self] in
            var failed: [String] = []
            for url in urls {
                do {
                    if url.pathExtension.lowercased() == "apk" {
                        try server.run(["install", "-r", url.path])
                    } else {
                        try server.run(["push", url.path, "/sdcard/Download/"])
                    }
                } catch {
                    failed.append(url.lastPathComponent)
                }
            }
            DispatchQueue.main.async {
                self.flash(failed.isEmpty ? "Sent \(urls.count) file(s)" : "Failed: \(failed.joined(separator: ", "))")
            }
        }
    }

    private func flash(_ text: String, seconds: TimeInterval = 4) {
        note = (text, Date().addingTimeInterval(seconds))
        refreshSubtitle()
    }

    private func refreshSubtitle() {
        if let note, note.until > Date() {
            window.subtitle = note.text
        } else {
            note = nil
            window.subtitle = String(format: "%@ · %.0f fps", link, fps)
        }
    }

    @objc private func openSettings(_ sender: Any?) {
        if settingsWindow == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsView { [weak self] in
                self?.reconnect()
            }))
            w.title = "DroidLink Settings"
            w.styleMask.remove(.resizable)
            w.isReleasedWhenClosed = false
            settingsWindow = w
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.center()
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    /// Apply server-side settings: closing the session makes sessionEnded() start a fresh one.
    private func reconnect() {
        if stream != nil { teardown() } else if pairing == nil { start() }
    }

    @objc private func showWindow(_ sender: Any?) {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    /// Menu state comes from here, so the menu bar and the status item always agree.
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(toggleScreen(_:)):
            item.state = screenOff ? .on : .off
            return control != nil
        case #selector(toggleMute(_:)):
            item.state = muted ? .on : .off
            return true
        case #selector(unlockPhone(_:)), #selector(copyScreenText(_:)), #selector(forgetPin(_:)):
            return server != nil
        default:
            return true
        }
    }

    private func connected(name: String, link: String, control: Control) {
        retries = 0
        window.title = name
        self.link = link
        fps = 0
        refreshSubtitle()
        view.control = control
        if Settings.screenOffOnConnect {
            screenOff = true
            control.setDisplayPower(false)
        }
    }

    /// "Plug in or scan" sheet. wifiOnly: opened from the menu while on USB, waits for a Wi-Fi connection.
    private func showPairing(wifiOnly: Bool) {
        guard pairing == nil else { return }
        if !wifiOnly { window.subtitle = "No phone" }
        let (name, password) = WifiPairing.newCredentials()
        let cancelled = Flag()
        let sheet = PairingSheet(
            qr: WifiPairing.qrImage(WifiPairing.qrPayload(name: name, password: password), size: 220),
            cancelTitle: wifiOnly ? "Cancel" : "Quit",
            onCancel: { [weak self] in
                cancelled.value = true
                if wifiOnly { self?.closePairing() } else { NSApp.terminate(nil) }
            })
        pairing = sheet
        window.beginSheet(sheet)

        Thread.detachNewThread { [self] in
            let ok = WifiPairing.waitForPhone(
                name: name, password: password, wifiOnly: wifiOnly,
                cancelled: { cancelled.value },
                status: { text in DispatchQueue.main.async { sheet.setStatus(text) } })
            DispatchQueue.main.async {
                guard ok else { return }
                self.closePairing()
                // From the menu we're still mirroring over USB; Wi-Fi takes over when the cable comes out.
                if wifiOnly { self.flash("Wi-Fi ready — unplug anytime", seconds: 10) } else { self.start() }
            }
        }
    }

    private func closePairing() {
        guard let pairing else { return }
        window.endSheet(pairing)
        self.pairing = nil
    }

    @objc private func pairOverWiFi(_ sender: Any?) { showPairing(wifiOnly: true) }

    private func macClipboardTick() {
        let pb = NSPasteboard.general
        guard pb.changeCount != pasteboardChange else { return }
        pasteboardChange = pb.changeCount
        guard let text = pb.string(forType: .string), text != lastSyncedText else { return }
        lastSyncedText = text
        control?.setClipboard(text, paste: false)
    }

    /// Phone → Mac. Remember it so the poll above doesn't bounce it straight back.
    private func deviceClipboard(_ text: String) {
        guard text != lastSyncedText else { return }
        lastSyncedText = text
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        pasteboardChange = pb.changeCount
    }

    /// Size the window to the device frame (new session = start or rotation), keeping its center.
    private func fit(width: Int, height: Int) {
        let w = CGFloat(width), h = CGFloat(height)
        guard let vf = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
        let scale = min(vf.height * 0.85 / h, vf.width * 0.85 / w)
        let center = NSPoint(x: window.frame.midX, y: window.frame.midY)
        window.contentAspectRatio = NSSize(width: w, height: h)
        var frame = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: w * scale, height: h * scale))
        frame.origin = NSPoint(x: center.x - frame.width / 2, y: center.y - frame.height / 2)
        window.setFrame(window.constrainFrameRect(frame, to: window.screen), display: true, animate: true)
        print("• session \(width)x\(height)")
    }

    private func fail(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "DroidLink"
        alert.informativeText = message
        alert.runModal()
        NSApp.terminate(nil)
    }

    /// Phone actions, built twice: once for the menu bar, once for the status item.
    private func phoneItems() -> [NSMenuItem] {
        func item(_ title: String, _ action: Selector, _ key: String,
                  _ mods: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
            i.keyEquivalentModifierMask = mods
            i.target = self
            return i
        }
        return [
            item("Turn Phone Screen Off", #selector(toggleScreen(_:)), "d"),
            item("Mute Audio", #selector(toggleMute(_:)), "m", [.command, .shift]),
            .separator(),
            item("Unlock Phone", #selector(unlockPhone(_:)), "u"),
            item("Copy Text from Screen", #selector(copyScreenText(_:)), "c", [.command, .shift]),
            .separator(),
            item("Pair over Wi-Fi…", #selector(pairOverWiFi(_:)), ""),
            item("Forget Saved PIN", #selector(forgetPin(_:)), ""),
        ]
    }

    /// Menu bar: ⌘Q/⌘W/⌘M + Phone. Phone shortcuts (⌘H/B/R/L/A/Z/C/V/X) live in MirrorView.
    private func menu() -> NSMenu {
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Settings…", action: #selector(openSettings(_:)), keyEquivalent: ",").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit DroidLink", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let phoneMenu = NSMenu(title: "Phone")
        phoneItems().forEach { phoneMenu.addItem($0) }

        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")

        let bar = NSMenu()
        for sub in [appMenu, phoneMenu, windowMenu] {
            let item = NSMenuItem()
            item.submenu = sub
            bar.addItem(item)
        }
        return bar
    }

    private func statusMenu() -> NSMenu {
        let m = NSMenu()
        m.addItem(withTitle: "Show DroidLink", action: #selector(showWindow(_:)), keyEquivalent: "").target = self
        m.addItem(.separator())
        phoneItems().forEach { m.addItem($0) }
        m.addItem(.separator())
        m.addItem(withTitle: "Settings…", action: #selector(openSettings(_:)), keyEquivalent: "").target = self
        m.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        return m
    }
}

/// Cancel flag shared with a background thread. ponytail: unsynchronized Bool, one writer, polled once a second.
final class Flag { var value = false }

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
