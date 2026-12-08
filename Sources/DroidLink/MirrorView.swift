import AppKit
import AVFoundation

/// Shows the video and turns Mac mouse/keyboard into Android input.
final class MirrorView: NSView {
    let display = AVSampleBufferDisplayLayer()
    var control: Control?
    /// Files dropped on the mirror (APK → install, anything else → push to Download).
    var onDropFiles: (([URL]) -> Void)?


    override init(frame: NSRect) {
        super.init(frame: frame)
        display.videoGravity = .resizeAspect
        display.backgroundColor = NSColor.clear.cgColor // letterbox shows the window's vibrancy
        wantsLayer = true
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { fatalError() }

    override func makeBackingLayer() -> CALayer { display }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: drag & drop

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        onDropFiles == nil ? [] : .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let urls = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
            !urls.isEmpty, let onDropFiles else { return false }
        onDropFiles(urls)
        return true
    }

    // MARK: mouse → touch

    /// View point → device video pixel, accounting for the aspect-fit letterbox. nil = outside the video.
    private func videoPoint(_ event: NSEvent) -> (x: Int, y: Int)? {
        guard let s = control?.videoSize, s.w > 0, s.h > 0 else { return nil }
        let p = convert(event.locationInWindow, from: nil)
        let scale = min(bounds.width / CGFloat(s.w), bounds.height / CGFloat(s.h))
        let w = CGFloat(s.w) * scale, h = CGFloat(s.h) * scale
        let x = (p.x - (bounds.width - w) / 2) / scale
        let y = (h - (p.y - (bounds.height - h) / 2)) / scale // AppKit y goes up, Android y goes down
        guard x >= 0, y >= 0, x < CGFloat(s.w), y < CGFloat(s.h) else { return nil }
        return (Int(x), Int(y))
    }

    private var touching = false

    override func mouseDown(with event: NSEvent) {
        guard let p = videoPoint(event) else { return }
        touching = true
        control?.touch(.down, x: p.x, y: p.y)
    }

    override func mouseDragged(with event: NSEvent) {
        guard touching else { return }
        // Clamp instead of dropping, so a drag that leaves the video still finishes cleanly.
        let s = control?.videoSize ?? (w: 0, h: 0)
        let p = videoPoint(event) ?? clampedPoint(event, s)
        control?.touch(.move, x: p.x, y: p.y)
    }

    override func mouseUp(with event: NSEvent) {
        guard touching else { return }
        touching = false
        let p = videoPoint(event) ?? clampedPoint(event, control?.videoSize ?? (w: 0, h: 0))
        control?.touch(.up, x: p.x, y: p.y)
    }

    private func clampedPoint(_ event: NSEvent, _ s: (w: Int, h: Int)) -> (x: Int, y: Int) {
        let p = convert(event.locationInWindow, from: nil)
        let x = max(0, min(bounds.width - 1, p.x)) / bounds.width * CGFloat(s.w)
        let y = (1 - max(0, min(bounds.height - 1, p.y)) / bounds.height) * CGFloat(s.h)
        return (Int(x), Int(y))
    }

    override func rightMouseDown(with event: NSEvent) { control?.backOrScreenOn() }

    override func scrollWheel(with event: NSEvent) {
        guard let p = videoPoint(event) else { return }
        // Trackpad gives points, mouse wheel gives lines (≈ notches).
        let div = event.hasPreciseScrollingDeltas ? Settings.scrollPointsPerNotch : 1
        control?.scroll(x: p.x, y: p.y, dx: -event.scrollingDeltaX / div, dy: event.scrollingDeltaY / div)
    }

    // MARK: keyboard

    /// Mac virtual keycode → Android keycode, for keys that aren't plain text.
    private static let keymap: [UInt16: Int32] = [
        36: 66, 76: 66,          // return, keypad enter → ENTER
        51: 67, 117: 112,        // delete → DEL, forward delete → FORWARD_DEL
        48: 61, 53: 111,         // tab, escape
        123: 21, 124: 22, 125: 20, 126: 19, // ← → ↓ ↑
        115: 122, 119: 123,      // home → MOVE_HOME, end → MOVE_END
        116: 92, 121: 93,        // page up / down
    ]

    private static func meta(_ flags: NSEvent.ModifierFlags) -> Int32 {
        var m: Int32 = 0
        if flags.contains(.shift) { m |= 0x1 }     // META_SHIFT_ON (shift+arrows selects)
        if flags.contains(.option) { m |= 0x2 }    // META_ALT_ON
        if flags.contains(.control) { m |= 0x1000 } // META_CTRL_ON
        return m
    }

    /// ⌘ shortcuts. Returning true keeps them away from AppKit (e.g. ⌘H would hide the app).
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // ⌘⇧… combos belong to the menu (⌘⇧M mute, ⌘⇧C copy text from screen).
        guard event.modifierFlags.contains(.command), !event.modifierFlags.contains(.shift), let control,
              let key = event.charactersIgnoringModifiers?.lowercased() else { return false }
        switch key {
        case "h": control.press(Control.home)
        case "b": control.press(Control.back)
        case "r": control.press(Control.appSwitch)
        case "l": control.press(Control.power)
        case "v": // paste the Mac clipboard into the focused field on the phone
            if let s = NSPasteboard.general.string(forType: .string) { control.setClipboard(s, paste: true) }
        case "c": control.getClipboard(copyKey: 1) // copy on phone; text syncs back to the Mac
        case "x": control.getClipboard(copyKey: 2)
        case "a": control.ctrl(29) // KEYCODE_A → select all
        case "z": control.ctrl(54) // KEYCODE_Z → undo (app-dependent)
        default: return false // ⌘Q, ⌘W, … stay with AppKit
        }
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard let control else { return }
        if let code = Self.keymap[event.keyCode] {
            control.key(.down, code, repeat: event.isARepeat ? 1 : 0, meta: Self.meta(event.modifierFlags))
            return
        }
        // Everything else is typed as text (handles any keyboard layout). Skip function-key private-use chars.
        guard event.modifierFlags.isDisjoint(with: [.command, .control]),
              let chars = event.characters, !chars.isEmpty,
              chars.unicodeScalars.allSatisfy({ $0.value >= 0x20 && !(0xF700...0xF8FF).contains($0.value) })
        else { return }
        control.text(chars)
    }

    override func keyUp(with event: NSEvent) {
        if let code = Self.keymap[event.keyCode] {
            control?.key(.up, code, meta: Self.meta(event.modifierFlags))
        }
    }
}
