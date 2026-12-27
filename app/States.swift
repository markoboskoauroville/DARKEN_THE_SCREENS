import Foundation

final class States {
    static let shared = States()
    typealias Values = [String: Double]
    static func name(_ dark: Bool) -> String { dark ? "DARK" : "LIGHT" }
    static let minContrast = 30.0                                  // under it Darkness.mendContrast puts the BenQ back to 50
    static let floor = 0.1                                         // a stored MacBook never has both its brightnesses under this
    private static let brightness: Set = ["luminance", "hardwareBrightness", "softwareBrightness"]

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
    }

    func values(dark: Bool, _ screen: Page.Screen) -> Values {
        lock.lock(); defer { lock.unlock() }
        if let v = stored[States.name(dark)]?[screen.name] { return v }
        var v = Values()
        let other = stored[States.name(!dark)]?[screen.name]
        for p in screen.params {
            if States.brightness.contains(p.id) { v[p.id] = dark ? 0 : p.home } else if other?[p.id] != nil { v[p.id] = p.home }
        }
        return v
    }

    func defaults(dark: Bool, _ screen: Page.Screen) -> Values {
        lock.lock(); defer { lock.unlock() }
        let kept = stored[States.name(dark)]?[screen.name] ?? [:]
        return Dictionary(uniqueKeysWithValues: screen.params.map { ($0.id, kept[$0.id] ?? $0.home) })
    }

    func knows(_ screen: Page.Screen) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return stored.values.contains { $0[screen.name] != nil }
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
