import AppKit
import Carbon

let VERSION = 16
let NAME = "Screen Brightness Darkening the Screen (Mantra)"
let APP_NAME = NAME


final class Darkness {
    static let shared = Darkness()
    private let lock = NSLock()
    private var _dark = false, _rev = Int(Date().timeIntervalSince1970)
    private func locked<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }
    var dark: Bool { locked { _dark } }
    var rev: Int { locked { _rev } }                               // grows when a state is on the screens: the open page reads them again
    let screens = DispatchQueue(label: "darkness.screens")         // one state at a time goes to the screens, or is stored
    var changed: () -> Void = {}
    private struct Before { let dark: Bool, values: [String: States.Values], dimmed: Bool, escape: Bool }
    private var _before: Before?
    private var before: Before? { get { locked { _before } } set { locked { _before = newValue } } }
    var wayBack: Bool { before != nil }
    var dimmed: Bool { before?.dimmed ?? false }
    var escape: Bool { before?.escape ?? false }
    var keyboard = true                                            // false: the G815 keyboard is left alone (--page-only)
    static let tool = ProcessInfo.processInfo.environment["DARKEN_BETTERDISPLAY"] ?? "/Applications/BetterDisplay.app/Contents/MacOS/BetterDisplay"

    func toggle() {
        screens.async {
            let dark = !self.dark && !Page.shared.tooDark()
            self.before = nil
            self.put(dark, black: true)
        }
    }

    func confirm(_ dark: Bool?, _ moved: [String: States.Values], window: Bool = false) -> [String] {
        screens.sync {
            let was = self.dark, old = self.before, all = Page.shared.screens
            var held: [String: States.Values] = [:]
            for s in all {
                var ids = States.lights.union((moved[s.name] ?? [:]).keys)
                if let dark { ids.formUnion(States.shared.values(dark: dark, s).keys) }
                held[s.name] = Page.shared.read(s, ids)
            }
            let failed: [String]
            if let dark { failed = self.put(dark, moved) } else { failed = Darkness.write(moved); self.locked { self._rev += 1 } }
            let now = Dictionary(uniqueKeysWithValues: all.map { ($0.name, Page.shared.read($0, States.lights)) })
            let less = all.contains { States.light(now[$0.name]!) < States.light(held[$0.name]!) - 0.001 }
            let black = all.contains { States.tooDark(now[$0.name]!) }, blackBefore = all.contains { States.tooDark(held[$0.name]!) }
            if let old, old.escape, self.dark || black { return failed }
            let fell = (self.dark && !was) || (black && !blackBefore)
            self.before = Before(dark: was, values: held, dimmed: less || fell, escape: window && fell)
            DispatchQueue.main.async { self.changed() }
            return failed
        }
    }

    func revert() -> [String] {
        screens.sync {
            guard let b = self.before else { return [] }
            self.before = nil
            if self.dark != b.dark { self.locked { self._dark = b.dark }; if self.keyboard { G815.night(b.dark) } }
            let failed = Darkness.write(b.values)
            self.locked { self._rev += 1 }
            DispatchQueue.main.async { self.changed() }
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
    private static var handlers: [UInt32: () -> Void] = [:]
    private var ref: EventHotKeyRef?
    private let id: UInt32
    private static let listen: Void = {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, e, _ in
            var k = EventHotKeyID()
            GetEventParameter(e, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &k)
            let n = k.id
            DispatchQueue.main.async { HotKey.handlers[n]?() }
            return noErr
        }, 1, &spec, nil, nil)
    }()
    init?(code: UInt32, mods: UInt32, id n: UInt32, _ act: @escaping () -> Void) {
        _ = HotKey.listen
        id = n
        guard RegisterEventHotKey(code, mods, EventHotKeyID(signature: OSType(0x44524B4E), id: n), GetApplicationEventTarget(), 0, &ref) == noErr else { return nil }   // 'DRKN'
        HotKey.handlers[n] = act
    }
    deinit { if let ref { UnregisterEventHotKey(ref); HotKey.handlers[id] = nil } }
}

final class Delegate: NSObject, NSApplicationDelegate {
    var hotkey: HotKey?, second: HotKey?
    func applicationDidFinishLaunching(_ n: Notification) {
        let arg = CommandLine.arguments
        if let i = arg.firstIndex(of: "--icon"), i + 1 < arg.count { exit(MenuIcon.picture(to: arg[i + 1]) ? 0 : 1) }
        if arg.contains("--page-only") {
            let port = arg.firstIndex(of: "--port").flatMap { $0 + 1 < arg.count ? UInt16(arg[$0 + 1]) : nil }
            Page.shared.start(port: port ?? Page.port)
            MenuIcon.shared.show()
            Darkness.shared.keyboard = false
            Darkness.shared.changed = { Board.shared.sync() }
            if ProcessInfo.processInfo.environment["DARKEN_TOGGLE"] != nil { listenToggle() }
            return
        }
        G815.listen()
        let go = { Darkness.shared.toggle() }
        hotkey = HotKey(code: UInt32(kVK_F1), mods: UInt32(controlKey | optionKey | cmdKey), id: 1, go)
        second = HotKey(code: UInt32(kVK_F1), mods: UInt32(controlKey | optionKey), id: 2, go)     // he says it both ways
        if second == nil { G815.log("⌃⌥F1 is taken by another app; ⌃⌥⌘F1 works") }
        Board.shared.keyOK = hotkey != nil
        Darkness.shared.changed = { Board.shared.sync() }
        Darkness.shared.fullLight()
        Page.shared.start()                                        // the slider page, http://127.0.0.1:8893
        MenuIcon.shared.show()                                     // its way in: the orange display in the menu bar
        if CommandLine.arguments.contains("--window") { Panel.shared.open(front: true) }
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in if Panel.shared.visible { Board.shared.sync(); Board.shared.read() } }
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
    func applicationShouldHandleReopen(_ s: NSApplication, hasVisibleWindows: Bool) -> Bool { Panel.shared.open(front: true); return false }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = Delegate()
app.delegate = delegate
app.run()
