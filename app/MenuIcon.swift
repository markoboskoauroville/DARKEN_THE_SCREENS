import AppKit

final class MenuIcon: NSObject {
    static let shared = MenuIcon()
    static let orange = NSColor(srgbRed: 0xE8 / 255, green: 0xA0 / 255, blue: 0x7A / 255, alpha: 1)
    private var item: NSStatusItem?

    static var image: NSImage {
        let i = NSImage(size: NSSize(width: 18, height: 16), flipped: false) { _ in
            orange.setStroke()
            let screen = NSBezierPath(roundedRect: NSRect(x: 1, y: 4.75, width: 16, height: 10.5), xRadius: 2, yRadius: 2)
            screen.lineWidth = 1.5; screen.stroke()
            let stand = NSBezierPath()
            for x in [7.25, 10.75] { stand.move(to: NSPoint(x: x, y: 4.5)); stand.line(to: NSPoint(x: x, y: 1.75)) }
            stand.move(to: NSPoint(x: 5, y: 1.25)); stand.line(to: NSPoint(x: 13, y: 1.25))
            stand.lineWidth = 1.25; stand.stroke()
            return true
        }
        i.isTemplate = false                                   // orange stays orange, never the menu bar's own white
        i.accessibilityDescription = "Screen Brightness: open the sliders"
        return i
    }

    func show() {
        let it = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        it.button?.image = MenuIcon.image
        it.button?.toolTip = "Screen Brightness Darkening the Screen: open the sliders"
        it.button?.target = self
        it.button?.action = #selector(press)
        item = it
    }

    @objc private func press() {
        let address = "http://127.0.0.1:\(Page.shared.port)"
        if let log = ProcessInfo.processInfo.environment["DARKEN_OPEN_LOG"] {
            try? address.write(toFile: log, atomically: true, encoding: .utf8)
        } else if let u = URL(string: address) {
            NSWorkspace.shared.open(u)
        }
    }

    static func picture(to path: String) -> Bool {
        let w = 18 + 72 + 36, h = 64 + 16
        guard let r = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4,
                                       hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: r) else { return false }
        NSGraphicsContext.current = context
        NSColor(white: 0.12, alpha: 1).setFill(); NSRect(x: 0, y: 0, width: w, height: h).fill()
        image.draw(in: NSRect(x: 8, y: (h - 16) / 2, width: 18, height: 16))
        image.draw(in: NSRect(x: 38, y: 8, width: 72, height: 64))
        context.flushGraphics()
        return (try? r.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))) != nil
    }
}
