import SwiftUI
import AppKit
import Carbon

final class Board: ObservableObject {
    static let shared = Board()
    typealias Held = [String: States.Values]                       // screen, id
    @Published private(set) var tab = ""
    @Published private(set) var real: Held = [:]                   // what the screens hold
    @Published private(set) var next: Held = [:]                   // moved, not confirmed
    @Published private(set) var to: Bool?                          // DARK (true) or LIGHT pressed, not confirmed
    @Published private(set) var dark = false
    @Published private(set) var live = false
    @Published private(set) var busy = false
    @Published private(set) var update = ""
    @Published private(set) var note = ""
    @Published private(set) var good = false
    @Published private(set) var black: [String] = []
    @Published var top = UserDefaults.standard.bool(forKey: "onTop") { didSet { UserDefaults.standard.set(top, forKey: "onTop"); Panel.shared.float() } }
    var keyOK = true
    private(set) var escapeKey: HotKey?
    private var rev = 0, settled = Date.distantPast
    private var touched: [String: Date] = [:], held: Set<String> = []
    private var want: [String: Double] = [:], sending: Set<String> = []

    private init() {
        let names = Page.shared.screens.map(\.name)
        tab = States.shared.tab.flatMap { names.contains($0) ? $0 : nil } ?? names.first ?? ""
    }
    var pending: Bool { to != nil || !next.isEmpty }
    func value(_ s: String, _ id: String) -> Double? { next[s]?[id] ?? real[s]?[id] }
    private func say(_ t: String, good g: Bool = false) { note = t; good = g }

    func sync() {
        let d = Darkness.shared
        if dark != d.dark { dark = d.dark }
        let l = States.shared.realtime
        if l != live { if l { drop() }; live = l }
        if black != States.shared.black { black = States.shared.black }
        if update != Page.shared.update { update = Page.shared.update }
        if !d.escape { escapeKey = nil } else if escapeKey == nil {
            escapeKey = HotKey(code: UInt32(kVK_Escape), mods: 0, id: 3) { Board.shared.escape() }
            if escapeKey == nil { G815.log("Escape is taken by another app; ⌃⌥⌘F1 leads back") }
        }
        if rev != d.rev { rev = d.rev; if Panel.shared.visible { read() } }
    }

    func read() {
        let asked = Date()
        DispatchQueue.global().async {
            let all = Page.shared.values()
            DispatchQueue.main.async {
                guard asked > self.settled else { return }
                for s in Page.shared.screens { for p in s.params {
                    let k = s.name + "/" + p.id
                    if self.held.contains(k) || self.sending.contains(k) || (self.touched[k] ?? .distantPast) > asked { continue }
                    let v = all[s.name]?[p.id]
                    if self.real[s.name]?[p.id] != v { self.real[s.name, default: [:]][p.id] = v }
                    if let v, self.to == nil, self.next[s.name]?[p.id] == v { self.hold(s.name, p.id, nil) }
                } }
            }
        }
    }


    func hand(_ s: String, _ id: String, on: Bool) { if on { held.insert(s + "/" + id) } else { held.remove(s + "/" + id) } }

    func move(_ s: String, _ p: Page.Param, _ x: Double) {
        let v = Fader.snap(p, x), k = s + "/" + p.id
        guard !busy, v != value(s, p.id) else { return }
        touched[k] = Date()
        if live { real[s, default: [:]][p.id] = v; want[k] = v; send(s, p) } else { hold(s, p.id, v == real[s]?[p.id] ? nil : v) }
    }
    private func hold(_ s: String, _ id: String, _ v: Double?) {
        next[s, default: [:]][id] = v
        if next[s]?.isEmpty == true { next[s] = nil }
    }
    private func send(_ s: String, _ p: Page.Param) {
        let k = s + "/" + p.id
        guard !sending.contains(k), let v = want.removeValue(forKey: k) else { return }
        sending.insert(k)
        DispatchQueue.global().async {
            let r = Page.shared.set(s, p.id, v)
            DispatchQueue.main.async {
                self.sending.remove(k)
                self.say(r.0 == 200 ? "" : "\(p.name): \(r.1["error"] ?? "")")
                self.send(s, p)
            }
        }
    }
    func home(_ s: Page.Screen, _ p: Page.Param) { move(s.name, p, States.shared.defaults(dark: dark, s)[p.id] ?? p.home) }

    func press(dark d: Bool) {
        if live { confirm(d, [:]); return }
        guard !busy else { return }
        drop(); to = d
        for s in Page.shared.screens { for (id, v) in States.shared.values(dark: d, s) where real[s.name]?[id] != v { hold(s.name, id, v) } }
    }
    func drop() { to = nil; next = [:] }
    func confirm(_ done: @escaping ([String]) -> Void = { _ in }) { confirm(to, next, done) }
    private func confirm(_ d: Bool?, _ moved: Held, _ done: @escaping ([String]) -> Void = { _ in }) {
        guard !busy, d != nil || !moved.isEmpty else { done(["nothing is held back"]); return }
        perform({ Darkness.shared.confirm(d, moved, window: true) }) { failed in
            if failed.isEmpty { self.real.merge(moved) { $0.merging($1) { $1 } }; self.drop() }
            done(failed)
        }
    }
    func revert(_ done: @escaping ([String]) -> Void = { _ in }) {
        guard !busy, Darkness.shared.wayBack else { done(["there is no confirm to go back from"]); return }
        drop(); perform({ Darkness.shared.revert() }, done)
    }
    func escape(_ done: @escaping ([String]) -> Void = { _ in }) {
        if pending, !busy { drop(); done([]) } else if Darkness.shared.dimmed { revert(done) } else { done([]) }
    }
    private func perform(_ job: @escaping () -> [String], _ done: @escaping ([String]) -> Void) {
        busy = true; say("")
        DispatchQueue.global(qos: .userInitiated).async {
            let failed = job()
            DispatchQueue.main.async {
                self.busy = false; self.settled = Date()
                if !failed.isEmpty { self.say("did not take the value: " + failed.sorted().joined(separator: ", ")) }
                done(failed); self.sync()
            }
        }
    }
    func realtime(_ on: Bool) { States.shared.realtime = on; sync() }
    func store() {
        guard !busy, !pending else { return }
        busy = true; say("")
        let screen = tab, state = States.name(dark)
        DispatchQueue.global().async {
            let r = Page.shared.store(screen, state)
            DispatchQueue.main.async { self.busy = false; self.say("\(r.1["said"] ?? r.1["error"] ?? "")", good: r.0 == 200); self.sync() }
        }
    }
    func select(_ name: String) {
        tab = name; States.shared.tab = name
        Panel.shared.place()
    }

    func state() -> [String: Any] {
        sync()
        let w = Panel.shared.window, f = w.frame
        return ["state": States.name(dark), "realtime": live, "pending": next, "pending_state": to.map { States.name($0) } as Any? ?? NSNull(), "tab": tab,
                "way_back": Darkness.shared.wayBack, "escape_key": escapeKey != nil,
                "window": ["open": w.isVisible, "screen": w.screen.map { Panel.name($0) } as Any? ?? NSNull(), "x": f.minX, "y": f.minY, "w": f.width, "h": f.height] as [String: Any]]
    }
}


final class Panel: NSObject {
    static let shared = Panel()
    private final class Win: NSWindow {
        override func sendEvent(_ e: NSEvent) {
            if e.type == .keyDown, e.keyCode == UInt16(kVK_Escape) { if !e.isARepeat { Board.shared.escape() }; return }
            if e.type == .keyDown, e.modifierFlags.contains(.command), e.charactersIgnoringModifiers == "w" { orderOut(nil); return }
            super.sendEvent(e)
        }
    }
    private final class Host: NSHostingView<PanelView> { override func acceptsFirstMouse(for e: NSEvent?) -> Bool { true } }
    private static let size = NSSize(width: 760, height: 660)
    private var timer: Timer?
    lazy var window: NSWindow = {
        let w = Win(contentRect: NSRect(origin: .zero, size: Panel.size), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: true)
        w.title = "Screen Brightness"; w.isReleasedWhenClosed = false; w.appearance = NSAppearance(named: .darkAqua)
        w.backgroundColor = Skin.copper.windowNSColor
        w.contentView = Host(rootView: PanelView()); w.contentMinSize = NSSize(width: 740, height: 560)
        w.setContentSize(Panel.size)
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            if self?.visible == true { self?.place() }
        }
        return w
    }()
    var visible: Bool { timer != nil && window.isVisible }

    func open(front: Bool) {
        if !window.isVisible { place() }
        float()
        if front { NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil) } else { window.orderFrontRegardless() }
        if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] t in
                if self?.window.isVisible == true { Board.shared.sync() } else { t.invalidate(); self?.timer = nil }
            }
        }
        Board.shared.sync(); Board.shared.read()                   // the monitor's own buttons may have changed it meanwhile
    }
    func close() { window.orderOut(nil) }
    func float() { window.level = Board.shared.top ? .floating : .normal }

    func place() {
        let all = NSScreen.screens, tab = Board.shared.tab
        let now = window.isVisible ? window.screen : nil
        if let now, Panel.name(now) != tab { return }
        guard let there = all.first(where: { Panel.name($0) != tab }) ?? (now == nil ? all.first : nil) else { return }
        let v = there.visibleFrame, w = min(window.frame.width, v.width), h = min(window.frame.height, v.height)
        window.setFrame(NSRect(x: (v.midX - w / 2).rounded(), y: (v.midY - h / 2).rounded(), width: w, height: h), display: true)
    }
    static func name(_ s: NSScreen) -> String {
        let id = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32 ?? 0
        let own = CGDisplayIsBuiltin(id) != 0 ? "Color LCD" : s.localizedName      // BetterDisplay's name of the built-in screen
        return Page.shared.screens.first { $0.display == own }?.name ?? s.localizedName
    }
}

private let on = Color(red: 0xE9 / 255, green: 0x85 / 255, blue: 0x3B / 255), onInk = Color(red: 0x16 / 255, green: 0x14 / 255, blue: 0x13 / 255)

private struct Key: View {
    let title: String, id: String
    var lit = false, waits = false, off = false
    var says: String?
    let act: () -> Void
    var body: some View {
        let sk = Skin.copper, shape = RoundedRectangle(cornerRadius: 6)
        Button(action: act) {
            Text(title).font(sk.label(13)).tracking(0.5).foregroundStyle(lit ? onInk : waits ? on : says == nil ? Color.white : sk.dim)
                .padding(.horizontal, 12).frame(height: 28)
                .background { if lit { shape.fill(on) } else { shape.fill(sk.panelFill) } }
                .overlay(shape.stroke(waits ? on : sk.line, style: StrokeStyle(lineWidth: 1, dash: waits ? [4, 3] : [])))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(off).opacity(off ? 0.45 : 1)
            .accessibilityIdentifier(id).accessibilityLabel(title).accessibilityValue(says ?? "")
    }
}
private struct Word: View {
    let title: String, id: String
    var lit = false
    let act: () -> Void
    var body: some View {
        Button(action: act) { Text(title).font(Skin.copper.label(14)).tracking(0.5).foregroundStyle(lit ? on : Skin.copper.dim).underline(lit && id.hasPrefix("tab")).contentShape(Rectangle()) }
            .buttonStyle(.plain).accessibilityIdentifier(id).accessibilityLabel(title).accessibilityValue(lit ? "on" : "off")
    }
}

struct PanelView: View {
    @ObservedObject private var b = Board.shared
    private let screens = Page.shared.screens
    private static let names: [String] = Page.shared.screens.flatMap(\.params).reduce(into: []) { if !$0.contains($1.name) { $0.append($1.name) } }
    private func tint(_ p: Page.Param) -> Color {
        let all = Skin.copper.strips, c = all[(PanelView.names.firstIndex(of: p.name) ?? 0) % all.count]
        return Color(red: c.0, green: c.1, blue: c.2)
    }
    private var line: String {
        if !Darkness.allowed { return "BetterDisplay is missing: it sets the light of both screens" }
        if !b.note.isEmpty { return b.note }
        if !b.keyOK { return "\u{2303}\u{2325}\u{2318}F1 is taken by another app, the buttons here still work" }
        if !b.black.isEmpty { return "DARK is stored black on \(b.black.joined(separator: " and ")). \u{2303}\u{2325}\u{2318}F1 or LIGHT brings the light back." }
        return b.pending ? "CONFIRM puts it on the screens, Escape drops it" : ""
    }
    var body: some View {
        let sk = Skin.copper
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 14) {
                Word(title: "v\(VERSION)", id: "version") { Page.shared.lookForUpdate() }.help("Look for a newer version and install it")
                if !b.update.isEmpty { Text(b.update).font(sk.label(12)).foregroundStyle(sk.dim) }
                Spacer()
                ForEach(screens, id: \.name) { s in Word(title: s.name, id: "tab \(s.name)", lit: b.tab == s.name) { b.select(s.name) } }
                Spacer()
                Word(title: "TOP", id: "top", lit: b.top) { b.top.toggle() }.help("Always above every other window")
                Word(title: "OFF", id: "off") { NSApp.terminate(nil) }.help("Quit the app; \u{2303}\u{2325}\u{2318}F1 stops working")
            }
            HStack(spacing: 8) {
                ForEach([true, false], id: \.self) { d in
                    Key(title: States.name(d), id: "state \(States.name(d))", lit: b.dark == d, waits: b.to == d && b.dark != d, off: b.busy, says: b.dark == d ? "on" : "off") { b.press(dark: d) }
                }
                Key(title: "REAL TIME", id: "realtime", lit: b.live, off: b.busy, says: b.live ? "on" : "off") { b.realtime(!b.live) }
                    .help("On: every move is on the screens at once. Off: nothing changes before CONFIRM")
                Key(title: "CONFIRM", id: "confirm", waits: b.pending, off: b.busy || !b.pending) { b.confirm() }.help("Potvrdi")
                Spacer()
                Key(title: "STORE AS DEFAULT", id: "store", off: b.busy || b.pending) { b.store() }
                    .help("Keep every \(b.tab) fader as it is now in \(States.name(b.dark))")
            }
            Text(line.isEmpty ? " " : line).font(.system(size: 12)).foregroundStyle(b.note.isEmpty || b.good ? sk.ink : sk.clip).lineLimit(2)
                .accessibilityIdentifier("note")
            if let s = screens.first(where: { $0.name == b.tab }) {
                HStack(spacing: 8) { ForEach(["HARDWARE", "SOFTWARE"], id: \.self) { group(s, $0) }; Spacer(minLength: 0) }
                HStack(spacing: 8) { group(s, "COLOUR"); Spacer(minLength: 0) }
            }
        }.padding(12).background(SkinBackdrop()).foregroundStyle(sk.ink).preferredColorScheme(.dark)
    }
    private func group(_ s: Page.Screen, _ name: String) -> some View {
        let sk = Skin.copper, box = RoundedRectangle(cornerRadius: 8)
        return VStack(alignment: .leading, spacing: 8) {
            Text(name).font(sk.label(11.5)).tracking(0.5).foregroundStyle(sk.dim).padding(.leading, 4)
            HStack(spacing: 0) { ForEach(s.params.filter { $0.group == name }, id: \.id) { strip(s, $0) } }
        }.padding(8).background(sk.panelFill, in: box).overlay(box.fill(sk.glow).allowsHitTesting(false)).overlay(box.stroke(sk.line, lineWidth: 1))
    }
    private func strip(_ s: Page.Screen, _ p: Page.Param) -> some View {
        let sk = Skin.copper, v = b.value(s.name, p.id), waits = b.next[s.name]?[p.id] != nil, c = tint(p)
        return VStack(spacing: 6) {
            Text(v.map { Fader.text(p, $0) } ?? "no answer").font(sk.value(15)).monospacedDigit().foregroundStyle(waits ? onInk : sk.accent)
                .frame(width: 70, height: 20).background(waits ? on : sk.well, in: RoundedRectangle(cornerRadius: 3))
            Fader(param: p, value: v, tint: c, move: { b.move(s.name, p, $0) }, home: { b.home(s, p) }, hold: { b.hand(s.name, p.id, on: $0) })
                .frame(width: 66).frame(minHeight: 110, maxHeight: .infinity).accessibilityIdentifier("fader \(s.name) \(p.id)")
            Text(p.name.uppercased()).font(sk.label(11.5)).lineLimit(3).minimumScaleFactor(0.8).multilineTextAlignment(.center).foregroundStyle(onInk)
                .frame(width: 80, height: 34).background(c.opacity(0.9), in: RoundedRectangle(cornerRadius: 4))
        }.frame(width: 86).opacity(v == nil ? 0.35 : 1).id(s.name + p.id)
    }
}
