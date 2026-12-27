import AppKit
import Carbon

let VERSION = 15
let NAME = "Screen Brightness Darkening the Screen (Mantra)"
let APP_NAME = NAME

enum Ink {
    static let green = NSColor(calibratedRed: 0.30, green: 0.82, blue: 0.45, alpha: 1)
    static let dim = NSColor(calibratedWhite: 0.55, alpha: 1)
    static let red = NSColor(calibratedRed: 0.95, green: 0.33, blue: 0.30, alpha: 1)
    static let amber = NSColor(calibratedRed: 1.0, green: 0.70, blue: 0.20, alpha: 1)
    static let x = NSColor(calibratedRed: 0x7A / 255, green: 0x80 / 255, blue: 0x87 / 255, alpha: 1)
}


final class Darkness {
    static let shared = Darkness()
    private let lock = NSLock()
    private var _dark = false, _rev = Int(Date().timeIntervalSince1970)
    private func locked<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }
    var dark: Bool { locked { _dark } }
    var rev: Int { locked { _rev } }                               // grows when a state is on the screens: the open page reads them again
    let screens = DispatchQueue(label: "darkness.screens")         // one state at a time goes to the screens, or is stored
    var changed: () -> Void = {}
    var keyboard = true                                            // false: the G815 keyboard is left alone (--page-only)
    static let tool = ProcessInfo.processInfo.environment["DARKEN_BETTERDISPLAY"] ?? "/Applications/BetterDisplay.app/Contents/MacOS/BetterDisplay"

    func toggle() {
        screens.async {
            let dark = !self.dark && !Page.shared.tooDark()
            self.put(dark, black: true)
        }
    }

    func confirm(_ dark: Bool?, _ moved: [String: States.Values]) -> [String] {
        screens.sync {
            if let dark { return self.put(dark, moved) }
            let failed = Darkness.write(moved)
            self.locked { self._rev += 1 }
            return failed
        }
    }

    @discardableResult private func put(_ dark: Bool, _ moved: [String: States.Values] = [:], black: Bool = false) -> [String] {
        locked { _dark = dark }
        if keyboard { G815.night(dark) }
        DispatchQueue.main.async { self.changed() }
        let failed = Darkness.apply(dark: dark, moved, black: black)
        locked { _rev += 1 }
        if !dark {
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) { if Darkness.mendContrast() { self.locked { self._rev += 1 } } }
        }
        return failed
    }

    @discardableResult private static func apply(dark: Bool, _ moved: [String: States.Values] = [:], black: Bool = false) -> [String] {
        let there = displays()
        let known = Page.shared.screens.filter { s in there.isEmpty || there.contains { $0.2 == s.display } }
        let others = there.filter { d in !Page.shared.screens.contains { $0.display == d.2 } }
        for (tag, _, _) in others { for kind in ["hardwareBrightness", "softwareBrightness"] { run(["set", "-tagID=\(tag)", "-\(kind)=\(dark ? 0 : 1)"], wait: true) } }
        var all = moved
        for s in known { all[s.name] = States.shared.values(dark: dark, s, black: black).merging(moved[s.name] ?? [:]) { $1 } }
        var failed = write(all)
        if !dark {
            var lift: [String: States.Values] = [:]
            for s in known {
                let sunk = States.sunk(Page.shared.read(s, States.picture)).filter { moved[s.name]?[$0] == nil }
                for p in s.params where sunk.contains(p.id) { lift[s.name, default: [:]][p.id] = p.home }
            }
            failed += write(lift)
        }
        return failed
    }

    private static func write(_ values: [String: States.Values]) -> [String] {
        let jobs = Page.shared.screens.flatMap { s in s.params.compactMap { p in values[s.name]?[p.id].map { (s, p, $0) } } }
        var failed: [String] = []
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: jobs.count) { i in
            let (s, p, x) = jobs[i]
            if Page.shared.write(p, x) { return }
            G815.log("\(s.name) did not take \(p.id) \(x)")
            lock.lock(); failed.append("\(s.name) \(p.name)"); lock.unlock()
        }
        return failed
    }

    func fullLight() {
        DispatchQueue.global().async {
            var tags = Darkness.displays()
            for _ in 0..<45 where tags.isEmpty { Thread.sleep(forTimeInterval: 2); tags = Darkness.displays() }
            G815.log("start: full light on \(tags.count) display(s)")
            for pass in 0..<2 {
                let mine = self.screens.sync { () -> Bool in
                    if self.dark { return false }
                    Darkness.apply(dark: false); return true
                }
                if !mine { return }
                Darkness.mendContrast()
                self.locked { self._rev += 1 }
                if pass == 0 { Thread.sleep(forTimeInterval: 8) }
            }
        }
    }

    @discardableResult static func mendContrast() -> Bool {
        var mended = false
        for (tag, builtin, _) in displays() where !builtin {
            guard let out = run(["get", "-tagID=\(tag)", "-ddc", "-vcp=contrast"], wait: true),
                  let now = Int(out.trimmingCharacters(in: .whitespacesAndNewlines)), now < 30 else { continue }
            run(["set", "-tagID=\(tag)", "-ddc=50", "-vcp=contrast"], wait: true)
            G815.log("contrast of display \(tag) was \(now), set to 50")
            mended = true
        }
        return mended
    }

    static func displays() -> [(String, Bool, String)] {
        guard let out = run(["get", "-identifiers"], wait: true),
              let arr = try? JSONSerialization.jsonObject(with: Data(("[" + out + "]").utf8)) as? [[String: Any]] else { return [] }
        return arr.compactMap { d in
            guard d["deviceType"] as? String == "Display", let tag = d["tagID"] as? String else { return nil }
            return (tag, (d["registryLocation"] as? String ?? "").contains("/disp0@"), d["originalName"] as? String ?? "")
        }
    }

    @discardableResult static func run(_ args: [String], wait: Bool) -> String? {
        let p = Process(); p.executableURL = URL(fileURLWithPath: tool); p.arguments = args
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        guard wait else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
        return String(data: data, encoding: .utf8)
    }

    static var allowed: Bool { FileManager.default.isExecutableFile(atPath: tool) }
}


enum G815 {
    static let id = "community.auroville.g815lights"
    static let q = DispatchQueue(label: "g815.night")
    static var acked = false
    static func log(_ t: String) {
        let d = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".darken")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        let f = DateFormatter(); f.dateFormat = "d.M.yyyy HH:mm:ss.SSS"
        let line = f.string(from: Date()) + "  " + t + "\n"
        let u = d.appendingPathComponent("log.txt")
        if let h = try? FileHandle(forWritingTo: u) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? line.write(to: u, atomically: true, encoding: .utf8) }
    }
    static var running: NSRunningApplication? { NSRunningApplication.runningApplications(withBundleIdentifier: id).first }
    static func appURL() -> URL? {
        if let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) { return u }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["/Applications/G815 Lights.app", home + "/Developer/G815_LIGHTS/build/G815 Lights.app"]
            .first { FileManager.default.fileExists(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }
    static func launch() -> Bool {
        guard let u = appURL() else { log("G815 Lights not found anywhere"); return false }
        log("starting G815 Lights: \(u.path)")
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-g", u.path, "--args", "--background"]
        try? p.run(); p.waitUntilExit()
        for _ in 0..<50 { if running != nil { break }; Thread.sleep(forTimeInterval: 0.1) }
        Thread.sleep(forTimeInterval: 1.5)             // its observer is up a moment after the process
        log(running != nil ? "G815 Lights is up" : "G815 Lights did not start")
        return running != nil
    }
    static func send(_ dark: Bool, wait: Double) -> Bool {
        acked = false
        DistributedNotificationCenter.default().postNotificationName(.init("community.auroville.g815lights.night"), object: nil,
            userInfo: ["on": dark ? "1" : "0"], deliverImmediately: true)
        let end = Date().addingTimeInterval(wait)
        while Date() < end && !acked { Thread.sleep(forTimeInterval: 0.05) }
        return acked
    }
    static func night(_ dark: Bool) {
        q.async {
            log("night \(dark ? "on" : "off")")
            if running == nil { log("G815 Lights is not running"); _ = launch() }
            if send(dark, wait: 1.5) { log("answered"); return }
            log("no answer from the API; restarting G815 Lights once")
            running?.terminate()
            for _ in 0..<50 { if running == nil { break }; Thread.sleep(forTimeInterval: 0.1) }
            if launch(), send(dark, wait: 3) { log("answered after the restart"); return }
            log("FAILED: G815 Lights never answered the night API")
        }
    }
    static func listen() {
        DistributedNotificationCenter.default().addObserver(forName: .init("community.auroville.g815lights.night.ack"), object: nil, queue: nil) { _ in acked = true }
    }
}

final class HotKey {
    static var handler: () -> Void = {}
    private var ref: EventHotKeyRef?
    private static let listen: Void = {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in DispatchQueue.main.async { HotKey.handler() }; return noErr },
                            1, &spec, nil, nil)
    }()
    init?(code: UInt32, mods: UInt32, id n: UInt32) {
        _ = HotKey.listen
        let id = EventHotKeyID(signature: OSType(0x44524B4E), id: n)            // 'DRKN'
        guard RegisterEventHotKey(code, mods, id, GetApplicationEventTarget(), 0, &ref) == noErr else { return nil }
    }
}


final class Window: NSObject {
    let window: NSWindow
    let state = NSTextField(labelWithString: "")
    let button = NSButton(title: "", target: nil, action: nil)
    var onTop = UserDefaults.standard.bool(forKey: "onTop")
    lazy var topWord: NSButton = {
        let b = NSButton(title: "TOP", target: self, action: #selector(toggleTop))
        b.isBordered = false
        b.setAccessibilityIdentifier("top"); b.setAccessibilityLabel("Top")
        b.toolTip = "Always on top: green, this window stays above every other window"
        return b
    }()
    lazy var perm: NSButton = {
        let b = NSButton(title: "PERMISSIONS", target: self, action: #selector(permissions))
        b.isBordered = false
        b.attributedTitle = NSAttributedString(string: "PERMISSIONS", attributes: [.font: NSFont.monospacedSystemFont(ofSize: 12, weight: .bold), .foregroundColor: Ink.amber])
        b.setAccessibilityIdentifier("permissions"); b.setAccessibilityLabel("Permissions")
        return b
    }()

    init(keyOK: Bool) {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 220), styleMask: [.titled, .closable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "\(NAME) v\(VERSION)"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 360, height: 200)
        super.init()

        func word(_ s: String, _ c: NSColor, _ sel: Selector?, size: CGFloat = 13) -> NSButton {
            let b = NSButton(title: s, target: self, action: sel)
            b.isBordered = false
            b.attributedTitle = NSAttributedString(string: s, attributes: [.font: NSFont.monospacedSystemFont(ofSize: size, weight: .bold), .foregroundColor: c])
            return b
        }
        func wrapping(_ s: String) -> NSTextField {
            let l = NSTextField(wrappingLabelWithString: s)
            l.font = .systemFont(ofSize: 13)
            l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            return l
        }
        let title = NSTextField(labelWithString: "SCREEN BRIGHTNESS AUTOMATIC")
        title.font = .monospacedSystemFont(ofSize: 13, weight: .bold)
        let x = NSButton(title: "", target: self, action: #selector(close))
        x.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "close")?.withSymbolConfiguration(.init(pointSize: 14, weight: .semibold))
        x.imagePosition = .imageOnly; x.isBordered = false; x.contentTintColor = Ink.x
        x.toolTip = "Close this window; Screen Brightness Darkening the Screen stays on and ⌃⌥⌘F1 still works"
        x.widthAnchor.constraint(equalToConstant: 28).isActive = true
        x.heightAnchor.constraint(equalToConstant: 28).isActive = true
        x.setAccessibilityIdentifier("close"); x.setAccessibilityLabel("Close window")
        let off = word("OFF", Ink.dim, #selector(quit))
        off.setAccessibilityIdentifier("off"); off.setAccessibilityLabel("Off")
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        perm.isHidden = Darkness.allowed
        perm.toolTip = "BetterDisplay is missing: it sets the brightness of both screens"
        let top = NSStackView(views: [title, word("ON", Ink.green, nil), off, spacer, topWord, perm, x])
        top.spacing = 10

        let key = wrapping(keyOK
            ? "⌃⌥⌘F1 or ⌃⌥F1 goes between DARK and LIGHT as you stored them on the slider page (until then completely dark and full light). From a screen too dark to see it always gives LIGHT."
            : "⌃⌥⌘F1 is taken by another app, so the key does nothing. The button below still works.")
        if !keyOK { key.textColor = Ink.red }
        state.font = .monospacedSystemFont(ofSize: 12, weight: .semibold)
        button.target = self; button.action = #selector(toggle)
        button.bezelStyle = .rounded
        let col = NSStackView(views: [top, key, NSStackView(views: [button, state]), NSView()])
        col.orientation = .vertical
        col.alignment = .leading
        col.spacing = 14
        col.edgeInsets = NSEdgeInsets(top: 10, left: 18, bottom: 12, right: 8)
        col.translatesAutoresizingMaskIntoConstraints = false
        for v in [top] { v.widthAnchor.constraint(equalTo: col.widthAnchor, constant: -26).isActive = true }
        key.widthAnchor.constraint(equalTo: col.widthAnchor, constant: -36).isActive = true
        let root = NSView()
        root.addSubview(col)
        NSLayoutConstraint.activate([col.leadingAnchor.constraint(equalTo: root.leadingAnchor), col.trailingAnchor.constraint(equalTo: root.trailingAnchor),
                                     col.topAnchor.constraint(equalTo: root.topAnchor), col.bottomAnchor.constraint(equalTo: root.bottomAnchor)])
        window.contentView = root
        floatTop()
        show()
    }

    func floatTop() {
        window.level = onTop ? .floating : .normal
        topWord.attributedTitle = NSAttributedString(string: "TOP", attributes: [.font: NSFont.monospacedSystemFont(ofSize: 13, weight: .bold), .foregroundColor: onTop ? Ink.green : Ink.dim])
        topWord.setAccessibilityValue(onTop ? "on" : "off")
    }
    @objc func toggleTop() {
        onTop.toggle()
        UserDefaults.standard.set(onTop, forKey: "onTop")
        floatTop()
    }

    func show() {
        let d = Darkness.shared.dark
        button.title = d ? "Light the screens" : "Darken the screens"
        state.stringValue = d ? "DARK" : "LIGHT"
        state.textColor = d ? Ink.dim : Ink.green
        perm.isHidden = Darkness.allowed
    }

    func open() {
        show()
        if !window.isVisible { window.center() }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    @objc func toggle() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { Darkness.shared.toggle() }
    }
    @objc func permissions() {
        NSWorkspace.shared.open(URL(string: "https://github.com/waydabber/BetterDisplay")!)
    }
    @objc func close() { window.orderOut(nil) }
    @objc func quit() { NSApp.terminate(nil) }
}

final class Delegate: NSObject, NSApplicationDelegate {
    var win: Window!
    var hotkey: HotKey?, second: HotKey?
    func applicationDidFinishLaunching(_ n: Notification) {
        let arg = CommandLine.arguments
        if let i = arg.firstIndex(of: "--icon"), i + 1 < arg.count { exit(MenuIcon.picture(to: arg[i + 1]) ? 0 : 1) }
        if arg.contains("--page-only") {
            let port = arg.firstIndex(of: "--port").flatMap { $0 + 1 < arg.count ? UInt16(arg[$0 + 1]) : nil }
            Page.shared.start(port: port ?? Page.port)
            MenuIcon.shared.show()
            Darkness.shared.keyboard = false
            if ProcessInfo.processInfo.environment["DARKEN_TOGGLE"] != nil { listenToggle() }
            return
        }
        G815.listen()
        HotKey.handler = { Darkness.shared.toggle() }
        hotkey = HotKey(code: UInt32(kVK_F1), mods: UInt32(controlKey | optionKey | cmdKey), id: 1)
        second = HotKey(code: UInt32(kVK_F1), mods: UInt32(controlKey | optionKey), id: 2)     // he says it both ways
        if second == nil { G815.log("⌃⌥F1 is taken by another app; ⌃⌥⌘F1 works") }
        win = Window(keyOK: hotkey != nil)
        if let i = CommandLine.arguments.firstIndex(of: "--shot"), i + 1 < CommandLine.arguments.count {
            let w = win.window, v = w.contentView!
            w.setContentSize(w.minSize); v.layoutSubtreeIfNeeded()
            if let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                v.cacheDisplay(in: v.bounds, to: rep)
                let img = NSImage(size: v.bounds.size)
                img.lockFocus()
                v.effectiveAppearance.performAsCurrentDrawingAppearance {
                    NSColor.windowBackgroundColor.setFill(); NSRect(origin: .zero, size: v.bounds.size).fill()
                }
                rep.draw(in: NSRect(origin: .zero, size: v.bounds.size), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                img.unlockFocus()
                if let t = img.tiffRepresentation, let r = NSBitmapImageRep(data: t) {
                    try? r.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: CommandLine.arguments[i + 1]))
                }
            }
            func ids(_ v: NSView) -> [String] { [v.accessibilityIdentifier()].filter { !$0.isEmpty } + v.subviews.flatMap(ids) }
            print("accessibility:", ids(v).joined(separator: " "))
            exit(0)
        }
        Darkness.shared.changed = { [weak self] in self?.win.show() }
        Darkness.shared.fullLight()
        Page.shared.start()                                        // the slider page, http://127.0.0.1:8893
        MenuIcon.shared.show()                                     // its way in: the orange display in the menu bar
        if CommandLine.arguments.contains("--window") { win.open() }
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.win.show() }
        listenToggle()
        Updater.mayRestart = { !Darkness.shared.dark }              // a start is LIGHT: never restart him out of the dark
        Updater.onStatus = { Page.shared.update = $0 }
        Updater.checkAtStart()
    }
    private func listenToggle() {
        let name = ProcessInfo.processInfo.environment["DARKEN_TOGGLE"] ?? "com.mantra.darkenthescreens.toggle"
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name(name), object: nil, queue: .main) { _ in
            Darkness.shared.toggle()
        }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ s: NSApplication, hasVisibleWindows: Bool) -> Bool { win.open(); return false }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = Delegate()
app.delegate = delegate
app.run()
