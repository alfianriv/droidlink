import AppKit
import VisionKit

/// "Copy Text from Screen": full-res screenshot → Live Text window.
/// All recognized text goes to the clipboard right away; any part can also be selected and ⌘C'd.
enum ScreenText {
    @MainActor
    static func show(png: Data, title: String) async -> NSWindow? {
        guard let image = NSImage(data: png) else { return nil }

        let imageView = NSImageView(image: image)
        imageView.imageScaling = .scaleProportionallyUpOrDown
        let overlay = ImageAnalysisOverlayView()
        overlay.trackingImageView = imageView
        overlay.preferredInteractionTypes = .textSelection
        overlay.autoresizingMask = [.width, .height]
        imageView.addSubview(overlay)

        let screen = NSScreen.main?.visibleFrame.size ?? NSSize(width: 1200, height: 900)
        let scale = min(screen.height * 0.8 / image.size.height, screen.width * 0.8 / image.size.width, 1)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: NSSize(width: image.size.width * scale, height: image.size.height * scale)),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = title
        window.isReleasedWhenClosed = false
        window.contentView = imageView
        overlay.frame = imageView.bounds
        window.contentAspectRatio = image.size
        window.center()
        window.makeKeyAndOrderFront(nil)

        let config = ImageAnalyzer.Configuration([.text])
        guard let analysis = try? await ImageAnalyzer().analyze(image, orientation: .up, configuration: config) else {
            window.subtitle = "No text recognized"
            return window
        }
        overlay.analysis = analysis
        let text = analysis.transcript
        if text.isEmpty {
            window.subtitle = "No text recognized"
        } else {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            window.subtitle = "All text copied — or select a part and press ⌘C"
        }
        return window
    }
}
