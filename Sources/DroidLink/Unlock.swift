import AppKit
import LocalAuthentication
import Security

/// Phone PIN in the login keychain, one per phone (keyed by hardware serial).
/// Reads are gated by Touch ID / Mac password in `authenticate` below.
// ponytail: legacy keychain + LAContext gate, because a biometric-ACL keychain item needs a signed,
// entitled app. Move to kSecAttrAccessControl once DroidLink ships as a signed .app (F6).
enum PinStore {
    private static func query(_ id: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "DroidLink phone PIN",
         kSecAttrAccount as String: id]
    }

    static func save(_ pin: String, for id: String) {
        SecItemDelete(query(id) as CFDictionary)
        var q = query(id)
        q[kSecValueData as String] = Data(pin.utf8)
        SecItemAdd(q as CFDictionary, nil)
    }

    static func load(for id: String) -> String? {
        var q = query(id)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func delete(for id: String) { SecItemDelete(query(id) as CFDictionary) }

    /// Touch ID, or the Mac password as fallback. Completion on the main thread.
    static func authenticate(_ completion: @escaping (Bool) -> Void) {
        let context = LAContext()
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "unlock your phone") { ok, _ in
            _ = context // keep it alive until the prompt finishes
            DispatchQueue.main.async { completion(ok) }
        }
    }

    /// Asks for the PIN once. nil = cancelled.
    static func prompt() -> String? {
        let alert = NSAlert()
        alert.messageText = "Phone PIN"
        alert.informativeText = "Saved in your Mac keychain. Touch ID is asked every time it's used."
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn, !field.stringValue.isEmpty else { return nil }
        return field.stringValue
    }
}

extension Control {
    /// Wake → swipe up → type PIN → Enter. Blocking (sleeps between steps); call off the main thread,
    /// and only after ScrcpyServer.isLocked() said yes.
    // ponytail: fixed delays tuned for a Samsung keyguard; make them adaptive only if they misfire.
    func unlock(pin: String) {
        let s = videoSize
        guard s.w > 0, s.h > 0 else { return }
        press(224) // KEYCODE_WAKEUP (no-op if already on)
        usleep(400_000)

        let x = s.w / 2, y0 = s.h * 8 / 10, y1 = s.h * 3 / 10
        touch(.down, x: x, y: y0)
        for i in 1...10 {
            usleep(15_000)
            touch(.move, x: x, y: y0 + (y1 - y0) * i / 10)
        }
        touch(.up, x: x, y: y1)
        usleep(600_000) // PIN pad animation

        text(pin)
        usleep(150_000)
        press(66) // ENTER (harmless if the keyguard already auto-confirmed)
    }
}
