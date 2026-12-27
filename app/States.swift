import Foundation

final class States {
    static let shared = States()
    typealias Values = [String: Double]
    static func name(_ dark: Bool) -> String { dark ? "DARK" : "LIGHT" }
    static let minContrast = 30.0                                  // under it Darkness.mendContrast puts the BenQ back to 50
    static let floor = 0.1                                         // a stored MacBook never has both its brightnesses under this
    private static let brightness: Set = ["luminance", "hardwareBrightness", "softwareBrightness"]
    static let seen = 0.3                                          // software brightness of the page's DARK until he stores his own

    static let picture: Set = ["contrast", "softwareContrast", "gain", "rGain", "gGain", "bGain"]
    static func sunk(_ v: Values) -> Set<String> {
        var out = Set(["softwareContrast", "gain"].filter { (v[$0] ?? 0) < -0.45 })
        if let c = v["contrast"], c < minContrast { out.insert("contrast") }
        let colours = ["rGain", "gGain", "bGain"]
        if colours.allSatisfy({ (v[$0] ?? 0) < -0.45 }) { out.formUnion(colours) }
        return out
    }
    static func tooDark(_ v: Values) -> Bool {
        light(v) < 0.15 || !sunk(v).isEmpty
    }
    static func light(_ v: Values) -> Double {
        let back = v["luminance"].map { $0 / 100 } ?? v["hardwareBrightness"] ?? 1
        return (0.1 + 0.9 * back) * (v["softwareBrightness"] ?? 1)
    }
    static let lights = picture.union(brightness)                  // every row that decides whether a screen can be seen

    private let file = ProcessInfo.processInfo.environment["DARKEN_STATES"].map { URL(fileURLWithPath: $0) }
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".darken/states.json")
    private let lock = NSLock()
    private var stored: [String: [String: Values]] = [:]           // state, screen, id

    private init() {
        guard let d = try? Data(contentsOf: file) else { return }
        guard let s = try? JSONDecoder().decode([String: [String: Values]].self, from: d) else {
            let aside = file.deletingPathExtension().appendingPathExtension("broken.json")
            try? FileManager.default.removeItem(at: aside); try? FileManager.default.moveItem(at: file, to: aside)
            G815.log("states: the file is broken, kept as \(aside.lastPathComponent); the first defaults are used"); return
        }
        for (state, screens) in s {
            for screen in Page.shared.screens { if let v = screens[screen.name] { stored[state, default: [:]][screen.name] = States.safe(screen, v) } }
        }
        for screen in Page.shared.screens {
            guard var v = stored["LIGHT"]?[screen.name], States.tooDark(v) else { continue }
            let lift = States.sunk(v).union(States.brightness)
            for p in screen.params where lift.contains(p.id) { v[p.id] = p.home }
            stored["LIGHT"]?[screen.name] = v
        }
    }

    var realtime: Bool {
        get { FileManager.default.fileExists(atPath: live.path) }
        set {
            if newValue {
                try? FileManager.default.createDirectory(at: live.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? Data().write(to: live)
            } else { try? FileManager.default.removeItem(at: live) }
        }
    }
    private var live: URL { file.deletingLastPathComponent().appendingPathComponent("realtime") }

    var tab: String? {
        get { try? String(contentsOf: tabFile, encoding: .utf8) }
        set {
            try? FileManager.default.createDirectory(at: tabFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? newValue?.write(to: tabFile, atomically: true, encoding: .utf8)
        }
    }
    private var tabFile: URL { file.deletingLastPathComponent().appendingPathComponent("tab") }

    var black: [String] {
        lock.lock(); defer { lock.unlock() }
        return (stored["DARK"] ?? [:]).filter { ($0.value["softwareBrightness"] ?? 1) < 0.05 }.keys.sorted()
    }

    func values(dark: Bool, _ screen: Page.Screen, black: Bool = false) -> Values {
        lock.lock(); defer { lock.unlock() }
        if let v = stored[States.name(dark)]?[screen.name] { return v }
        var v = Values()
        let other = stored[States.name(!dark)]?[screen.name]
        for p in screen.params {
            if States.brightness.contains(p.id) { v[p.id] = !dark ? p.home : p.id == "softwareBrightness" && !black ? States.seen : 0 } else if other?[p.id] != nil { v[p.id] = p.home }
        }
        return v
    }

    func defaults(dark: Bool, _ screen: Page.Screen) -> Values {
        lock.lock(); defer { lock.unlock() }
        let kept = stored[States.name(dark)]?[screen.name] ?? [:]
        return Dictionary(uniqueKeysWithValues: screen.params.map { ($0.id, kept[$0.id] ?? $0.home) })
    }

    func store(dark: Bool, _ screen: Page.Screen, _ v: Values) -> Values? {
        lock.lock(); defer { lock.unlock() }
        let kept = States.safe(screen, v)
        var new = stored
        new[States.name(dark), default: [:]][screen.name] = kept
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let d = try? e.encode(new), (try? d.write(to: file, options: .atomic)) != nil else { return nil }
        stored = new
        return kept
    }

    private static func safe(_ screen: Page.Screen, _ v: Values) -> Values {
        var out = Values()
        for p in screen.params { if let x = v[p.id], x.isFinite { out[p.id] = min(p.max, max(p.min, x)) } }
        if let c = out["contrast"], c < minContrast { out["contrast"] = 50 }
        if let h = out["hardwareBrightness"], let s = out["softwareBrightness"], h < floor, s < floor { out["softwareBrightness"] = floor }
        return out
    }
}
