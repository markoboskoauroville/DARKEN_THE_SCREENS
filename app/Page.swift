import AppKit
import Network

final class Page {
    static let shared = Page()
    static let port: UInt16 = 8893

    struct Param: Decodable {
        let id, name, group: String
        let min, max, step, home: Double                           // home: neutral, what LIGHT means for this row
        let read, write: [String]
    }
    struct Screen: Decodable {
        let name: String; let params: [Param]
        var display: String? {
            let key = "-originalName="
            return params.lazy.flatMap(\.write).first { $0.hasPrefix(key) }.map { String($0.dropFirst(key.count)) }
        }
    }
    private struct Table: Decodable { let screens: [Screen] }

    private(set) var port = Page.port
    private var listener: NWListener?
    private let net = DispatchQueue(label: "page.net")
    private let work = DispatchQueue(label: "page.work", attributes: .concurrent)
    private let writes = DispatchQueue(label: "page.writes")       // one write at a time, 10 a second at most
    private let ddc = NSLock()                                     // the BenQ answers one DDC question at a time
    let screens: [Screen] = {
        guard let u = Bundle.main.url(forResource: "params", withExtension: "json"), let d = try? Data(contentsOf: u),
              let t = try? JSONDecoder().decode(Table.self, from: d) else { G815.log("page: params.json is missing or broken"); return [] }
        return t.screens
    }()

    func start(port p: UInt16 = Page.port) {
        port = p
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: p)!)
        guard let l = try? NWListener(using: params) else { G815.log("page: no listener on \(p)"); return }
        l.stateUpdateHandler = { [weak self] st in
            guard case .failed(let e) = st else { return }
            G815.log("page: port \(p): \(e); again in 10 s")
            l.cancel()
            self?.net.asyncAfter(deadline: .now() + 10) { self?.start(port: p) }
        }
        l.newConnectionHandler = { [weak self] c in
            guard let self else { return }
            c.start(queue: self.net)
            self.net.asyncAfter(deadline: .now() + 30) { c.cancel() }
            self.receive(c, Data())
        }
        l.start(queue: net)
        listener = l
    }


    private func run(_ cmd: [String]) -> String? {
        let bus = cmd[0].hasSuffix("m1ddc") || cmd.contains("-ddc")
        if bus { ddc.lock() }
        defer { if bus { ddc.unlock() } }
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: cmd[0]); p.arguments = Array(cmd.dropFirst())
        p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let stop = DispatchWorkItem { p.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: stop)
        let out = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit(); stop.cancel()
        return p.terminationStatus == 0 ? String(decoding: out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) : nil
    }

    private func read(_ rows: [Param]) -> [Double?] {
        var values = [Double?](repeating: nil, count: rows.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: rows.count) { i in
            guard let v = run(rows[i].read).flatMap(Double.init), v.isFinite else { return }
            lock.lock(); values[i] = v; lock.unlock()
        }
        return values
    }

    func read(_ s: Screen, _ ids: Set<String>) -> States.Values {
        let rows = s.params.filter { ids.contains($0.id) }
        var v = States.Values()
        for (p, x) in zip(rows, read(rows)) { if let x { v[p.id] = x } }
        return v
    }

    func tooDark() -> Bool {
        screens.contains { States.tooDark(read($0, States.picture.union(States.lights))) }
    }

    func write(_ p: Param, _ v: Double) -> Bool {
        let text = p.step >= 1 ? String(Int(v.rounded())) : String(format: "%.4f", v)
        return run(p.write.map { $0.replacingOccurrences(of: "{value}", with: text) }) != nil
    }

    func values() -> [String: States.Values] {
        let v = read(screens.flatMap(\.params))
        var i = 0, out: [String: States.Values] = [:]
        for s in screens { for p in s.params { if let x = v[i] { out[s.name, default: [:]][p.id] = x }; i += 1 } }
        return out
    }

    private func state() -> [String: Any] {
        let values = read(screens.flatMap(\.params))
        var i = 0
        let board = DispatchQueue.main.sync { Board.shared.state() }
        let table: [String: Any] = ["version": VERSION, "screens": screens.map { s in
            ["name": s.name, "params": s.params.map { p -> [String: Any] in
                defer { i += 1 }
                return ["id": p.id, "name": p.name, "group": p.group, "min": p.min, "max": p.max, "step": p.step, "value": values[i] as Any? ?? NSNull()]
            }] as [String: Any]
        }]
        return table.merging(board) { a, _ in a }
    }

    private static func number(_ x: Any?) -> Double? { (x as? NSNumber)?.doubleValue ?? (x as? String).flatMap(Double.init) }

    private func set(_ body: Data) -> (Int, [String: Any]) {
        guard let j = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let screen = j["screen"] as? String, let id = j["id"] as? String, let v = Page.number(j["value"])
        else { return (400, ["error": "send {screen, id, value}"]) }
        return set(screen, id, v)
    }
    func set(_ screen: String, _ id: String, _ v: Double) -> (Int, [String: Any]) {
        guard let p = screens.first(where: { $0.name == screen })?.params.first(where: { $0.id == id })
        else { return (404, ["error": "no such screen or id"]) }
        guard v.isFinite, v >= p.min - 1e-9, v <= p.max + 1e-9 else { return (400, ["error": "\(p.min) to \(p.max)"]) }
        let ok = writes.sync { () -> Bool in
            let t = Date()
            defer { Thread.sleep(forTimeInterval: Swift.max(0, 0.1 + t.timeIntervalSinceNow)) }
            return write(p, v)
        }
        return ok ? (200, ["value": v]) : (502, ["error": "the screen did not take the value"])
    }


    private var _update = ""
    private let updateLock = NSLock()
    var update: String {                                           // what the updater says, shown beside the version
        get { updateLock.lock(); defer { updateLock.unlock() }; return _update }
        set { updateLock.lock(); _update = newValue; updateLock.unlock() }
    }
    func lookForUpdate() {
        Updater.onStatus = { Page.shared.update = $0; Board.shared.sync() }
        Updater.checkAtStart(delay: 0, manual: true)
    }


    private func board(_ path: String, _ body: Data) -> (Int, [String: Any]) {
        let j = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        func wait(_ start: @escaping (@escaping ([String]) -> Void) -> Void) -> (Int, [String: Any]) {
            let done = DispatchSemaphore(value: 0)
            var failed: [String] = []
            DispatchQueue.main.async { start { failed = $0; done.signal() } }
            done.wait()
            return failed.isEmpty ? (200, ["ok": true]) : (409, ["error": failed.joined(separator: ", ")])
        }
        switch path {
        case "/confirm": return wait { Board.shared.confirm($0) }
        case "/escape": return wait { Board.shared.escape($0) }
        case "/revert": return wait { Board.shared.revert($0) }
        case "/tab":
            guard let s = j["screen"] as? String, screens.contains(where: { $0.name == s }) else { return (404, ["error": "send {screen: \(screens.map(\.name).joined(separator: " or "))}"]) }
            DispatchQueue.main.sync { Board.shared.select(s) }
        case "/window":
            guard let open = j["open"] as? Bool else { return (400, ["error": "send {open: true or false}"]) }
            DispatchQueue.main.sync { if open { Panel.shared.open(front: false) } else { Panel.shared.close() } }
        default:                                                   // /pending
            if States.shared.realtime { return (409, ["error": "REAL TIME is on: /set and /switch act at once"]) }
            if let to = j["to"] as? String, ["DARK", "LIGHT"].contains(to) { DispatchQueue.main.sync { Board.shared.press(dark: to == "DARK") }; break }
            guard let s = j["screen"] as? String, let id = j["id"] as? String, let v = Page.number(j["value"]) else { return (400, ["error": "send {screen, id, value} or {to: DARK or LIGHT}"]) }
            guard let p = screens.first(where: { $0.name == s })?.params.first(where: { $0.id == id }) else { return (404, ["error": "no such screen or id"]) }
            guard v.isFinite, v >= p.min - 1e-9, v <= p.max + 1e-9 else { return (400, ["error": "\(p.min) to \(p.max)"]) }
            DispatchQueue.main.sync { Board.shared.move(s, p, v) }
        }
        return (200, ["ok": true])
    }


    private func on() -> [String: Any] {
        var all: [String: Any] = [:]
        for dark in [true, false] {
            all[States.name(dark)] = Dictionary(uniqueKeysWithValues: screens.map { ($0.name, States.shared.values(dark: dark, $0)) })
        }
        let dark = Darkness.shared.dark
        let defaults = Dictionary(uniqueKeysWithValues: screens.map { ($0.name, States.shared.defaults(dark: dark, $0)) })
        return ["state": States.name(dark), "rev": Darkness.shared.rev, "states": all, "defaults": defaults, "update": update,
                "realtime": States.shared.realtime, "black": States.shared.black, "version": VERSION]
    }

    private func change(_ body: Data) -> (Int, [String: Any]) {
        guard let j = try? JSONSerialization.jsonObject(with: body) as? [String: Any], let to = j["to"] as? String, ["DARK", "LIGHT"].contains(to)
        else { return (400, ["error": "send {to: DARK or LIGHT}"]) }
        _ = Darkness.shared.confirm(to == "DARK", [:])
        return (200, ["state": States.name(Darkness.shared.dark), "rev": Darkness.shared.rev])
    }

    private func confirm(_ body: Data) -> (Int, [String: Any]) {
        let wrong = (400, ["error": "send {to: DARK or LIGHT, values: {screen: {id: value}}}"] as [String: Any])
        guard let j = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return wrong }
        if j.isEmpty { return board("/confirm", body) }
        let to = j["to"] as? String
        if j["to"] != nil, to != "DARK", to != "LIGHT" { return wrong }
        var moved: [String: States.Values] = [:]
        for (screen, rows) in j["values"] as? [String: [String: Any]] ?? [:] {
            for (id, x) in rows {
                guard let p = screens.first(where: { $0.name == screen })?.params.first(where: { $0.id == id }) else { return (404, ["error": "no such screen or id"]) }
                guard let v = Page.number(x), v.isFinite, v >= p.min - 1e-9, v <= p.max + 1e-9 else { return (400, ["error": "\(p.name): \(p.min) to \(p.max)"]) }
                moved[screen, default: [:]][id] = v
            }
        }
        guard to != nil || !moved.isEmpty else { return wrong }
        let failed = Darkness.shared.confirm(to.map { $0 == "DARK" }, moved)
        return failed.isEmpty ? (200, ["state": States.name(Darkness.shared.dark), "rev": Darkness.shared.rev])
            : (502, ["error": "did not take the value: " + failed.sorted().joined(separator: ", ")])
    }

    private func realtime(_ body: Data) -> (Int, [String: Any]) {
        guard let j = try? JSONSerialization.jsonObject(with: body) as? [String: Any], let on = j["on"] as? Bool else { return (400, ["error": "send {on: true or false}"]) }
        DispatchQueue.main.sync { Board.shared.realtime(on) }
        return (200, ["realtime": States.shared.realtime])
    }

    private func store(_ body: Data) -> (Int, [String: Any]) {
        guard let j = try? JSONSerialization.jsonObject(with: body) as? [String: Any], let name = j["screen"] as? String, let state = j["state"] as? String
        else { return (400, ["error": "send {screen, state}"]) }
        return store(name, state)
    }
    func store(_ name: String, _ state: String) -> (Int, [String: Any]) {
        guard let s = screens.first(where: { $0.name == name }) else { return (404, ["error": "no such screen"]) }
        return Darkness.shared.screens.sync {
            let dark = Darkness.shared.dark
            guard States.name(dark) == state else { return (409, ["error": "\(States.name(dark)) is on now, nothing stored"]) }
            let now = writes.sync { read(s.params) }
            var v = States.Values()
            for (p, x) in zip(s.params, now) {
                guard let x else { return (502, ["error": "\(p.name) gave no answer, nothing stored"]) }
                v[p.id] = x
            }
            if let c = v["contrast"], c < States.minContrast {
                return (400, ["error": "contrast \(Int(c)) is under \(Int(States.minContrast)), nothing stored: the app takes that for a fault and puts it back to 50"])
            }
            if !dark, States.tooDark(v) { return (400, ["error": "\(name) is too dark to be LIGHT, nothing stored: LIGHT is the way back"]) }
            guard let kept = States.shared.store(dark: dark, s, v) else { return (500, ["error": "the file could not be written, nothing stored"]) }
            var said = "\(name) stored in \(state)"
            if kept != v { said += ", with software brightness \(Int(States.floor * 100)) % so that the screen is never black" }
            return (200, ["said": said])
        }
    }


    private func html() -> Data? {
        guard let u = Bundle.main.url(forResource: "page", withExtension: "html"), var t = try? String(contentsOf: u, encoding: .utf8) else { return nil }
        func esc(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: "\"", with: "&quot;")
        }
        let tabs = screens.map { "<button role=\"tab\" class=\"tab\" data-screen=\"\(esc($0.name))\">\(esc($0.name))</button>" }.joined()
        func strip(_ s: Screen, _ p: Param) -> String {
            let what = "data-screen=\"\(esc(s.name))\" data-id=\"\(esc(p.id))\""
            let range = "data-min=\"\(p.min)\" data-max=\"\(p.max)\" data-step=\"\(p.step)\" data-home=\"\(p.home)\""
            return "<div class=\"strip\"><output></output><div class=\"fader\" \(what) \(range) role=\"slider\" tabindex=\"0\" aria-label=\"\(esc(p.name))\"></div><div class=\"name\">\(esc(p.name))</div></div>"
        }
        var panels = ""
        for s in screens {
            var groups: [String] = []
            for p in s.params where !groups.contains(p.group) { groups.append(p.group) }
            panels += "<div class=\"screen\" role=\"tabpanel\" data-screen=\"\(esc(s.name))\" hidden>"
            for g in groups {
                let strips = s.params.filter { $0.group == g }.map { strip(s, $0) }.joined()
                panels += "<section><h2>\(esc(g))</h2><div class=\"strips\">\(strips)</div></section>"
            }
            panels += "</div>"
        }
        t = t.replacingOccurrences(of: "{{VERSION}}", with: "v\(VERSION)")
            .replacingOccurrences(of: "{{TABS}}", with: tabs).replacingOccurrences(of: "{{SCREENS}}", with: panels)
        return Data(t.utf8)
    }


    private func receive(_ c: NWConnection, _ have: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, done, err in
            guard let self else { return }
            let buf = have + (data ?? Data())
            if let end = buf.range(of: Data("\r\n\r\n".utf8)) {
                let lines = String(decoding: buf[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
                var h: [String: String] = [:]
                for l in lines.dropFirst() {
                    if let i = l.firstIndex(of: ":") { h[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces) }
                }
                let body = Data(buf[end.upperBound...]), need = Int(h["content-length"] ?? "0") ?? 0
                if need >= 0, need <= 4096, body.count >= need {
                    self.work.async { self.answer(c, lines[0].components(separatedBy: " "), h, body.prefix(need)) }
                    return
                }
            }
            if done || err != nil || buf.count > 32768 { c.cancel() } else { self.receive(c, buf) }
        }
    }

    private func answer(_ c: NWConnection, _ line: [String], _ h: [String: String], _ body: Data) {
        var code = 200, type = "application/json; charset=utf-8", out = Data()
        func json(_ o: [String: Any]) { out = (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])) ?? Data() }
        let mine = ["127.0.0.1:\(port)", "localhost:\(port)"]
        let origin = h["origin"].map { o in mine.contains { "http://" + $0 == o } } ?? true
        let path = line.count > 1 ? line[1].components(separatedBy: "?")[0] : ""
        if !mine.contains(h["host"] ?? "") || !origin { code = 403; json(["error": "only from this Mac's own page"]) }
        else {
            switch (line[0], path) {
            case ("GET", "/"):
                if let p = html() { out = p; type = "text/html; charset=utf-8" } else { code = 500; json(["error": "page.html is missing"]) }
            case ("GET", "/state"): json(state())
            case ("GET", "/on"): json(on())
            case ("POST", "/set") where h["origin"] != nil && !States.shared.realtime:      // a page open since before v15
                code = 409; json(["error": "REAL TIME is off, reload the page"])
            case ("POST", "/set"), ("POST", "/switch"), ("POST", "/confirm"), ("POST", "/realtime"), ("POST", "/store"), ("POST", "/update"),
                 ("POST", "/pending"), ("POST", "/escape"), ("POST", "/revert"), ("POST", "/tab"), ("POST", "/window"):
                if h["content-type"]?.hasPrefix("application/json") == true {
                    let r = path == "/set" ? set(body) : path == "/confirm" ? confirm(body) : path == "/realtime" ? realtime(body) : path == "/switch" ? change(body) : path == "/store" ? store(body) : path == "/update" ? { DispatchQueue.main.sync { lookForUpdate() }; return (200, ["ok": true]) }() : board(path, body)
                    code = r.0; json(r.1)
                } else { code = 415; json(["error": "send application/json"]) }
            default: code = 404; json(["error": "GET /, /state, /on, POST /set, /switch, /confirm, /realtime, /store, /update, /pending, /escape, /revert, /tab, /window"])
            }
        }
        let head = "HTTP/1.1 \(code) \(code == 200 ? "OK" : "Error")\r\nContent-Type: \(type)\r\nContent-Length: \(out.count)\r\nCache-Control: no-store\r\nX-Frame-Options: DENY\r\nConnection: close\r\n\r\n"
        c.send(content: Data(head.utf8) + out, completion: .contentProcessed { _ in c.cancel() })
    }
}
