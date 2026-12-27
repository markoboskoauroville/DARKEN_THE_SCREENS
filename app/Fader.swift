import SwiftUI

struct Fader: View {
    let param: Page.Param
    let value: Double?
    let tint: Color
    let move: (Double) -> Void
    let home: () -> Void
    let hold: (Bool) -> Void                                       // the hand is on it
    @State private var dragging = false
    @State private var down = false
    @State private var long: DispatchWorkItem?
    @State private var lastTap = Date.distantPast
    @FocusState private var focus: Bool

    static func text(_ p: Page.Param, _ v: Double) -> String {
        p.step >= 1 ? String(Int(v.rounded())) : p.min < 0 ? sign(v) + String(format: "%.2f", abs(v)) : "\(Int((v * 100).rounded())) %"
    }
    private static func sign(_ v: Double) -> String { v > 0.004 ? "+" : v < -0.004 ? "\u{2212}" : "" }
    static func snap(_ p: Page.Param, _ v: Double) -> Double { min(p.max, max(p.min, ((v / p.step).rounded() * p.step * 10000).rounded() / 10000)) }
    private func mark(_ v: Double) -> String {
        param.step >= 1 ? String(format: "%g", v) : param.min < 0 ? Fader.sign(v) + String(format: "%g", (abs(v) * 100).rounded() / 100) : String(format: "%g", v * 100)
    }

    var body: some View {
        let sk = Skin.copper, span = param.max - param.min, now = ((value ?? param.min) - param.min) / span
        GeometryReader { g in
            let h = g.size.height - 34
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 2.5).fill(sk.well).overlay(RoundedRectangle(cornerRadius: 2.5).stroke(sk.line, lineWidth: 1))
                    .frame(width: 5).frame(maxHeight: .infinity).padding(.vertical, 17).offset(x: 15)
                ForEach([0, 0.25, 0.5, 0.75, 1], id: \.self) { p in
                    let v = param.min + span * p, strong = param.min < 0 && p == 0.5
                    let on = dragging && abs(now - p) * h < 3.5
                    HStack(spacing: 2) {
                        Rectangle().fill(on ? tint : strong ? sk.accent : sk.dim.opacity(0.7)).frame(width: on ? 10 : strong ? 8 : 5, height: on ? 2 : 1)
                        Text(mark(v)).font(sk.value(on ? 13 : strong ? 11 : 10)).foregroundStyle(on ? Color.white : strong ? sk.accent : sk.dim).fixedSize()
                            .shadow(color: on ? tint.opacity(0.95) : .clear, radius: on ? 5 : 0)
                    }.frame(height: 12).offset(x: 35, y: 11 + h * (1 - p)).animation(.easeOut(duration: on ? 0.05 : 0.35), value: on)
                }
                SkinFaderCap(tint: tint).overlay(RoundedRectangle(cornerRadius: 6).stroke(sk.accent2, lineWidth: focus ? 1 : 0)).offset(x: 2, y: h * (1 - now))
            }
            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { e in
                if !down {
                    down = true; focus = true; hold(true)
                    let w = DispatchWorkItem { long = nil; lastTap = .distantPast; home() }
                    long = w; DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: w)
                }
                if !dragging, long != nil, hypot(e.translation.width, e.translation.height) >= 3 { long?.cancel(); long = nil; dragging = true }
                if dragging { move(at(e.location.y, h)) }
            }.onEnded { e in
                let tapped = long != nil
                long?.cancel(); long = nil; down = false; dragging = false; hold(false)
                guard tapped else { return }
                if Date().timeIntervalSince(lastTap) < 0.4 { lastTap = .distantPast; home() } else { lastTap = Date(); move(at(e.location.y, h)) }
            })
        }
        .focusable().focused($focus).focusEffectDisabled()
        .onKeyPress(keys: [.upArrow, .rightArrow, .downArrow, .leftArrow, .pageUp, .pageDown]) { k in
            step([.upArrow, .rightArrow].contains(k.key) ? 1 : k.key == .pageUp ? 10 : k.key == .pageDown ? -10 : -1); return .handled
        }
        .accessibilityElement(children: .ignore).accessibilityLabel(param.name)
        .accessibilityValue(value.map { Fader.text(param, $0) } ?? "no answer")
        .accessibilityAdjustableAction { step($0 == .increment ? 1 : -1) }
        .disabled(value == nil)
    }
    private func at(_ y: CGFloat, _ h: CGFloat) -> Double { param.min + (param.max - param.min) * min(1, max(0, 1 - (y - 17) / h)) }
    private func step(_ n: Double) { if let value { move(value + n * param.step) } }
}
