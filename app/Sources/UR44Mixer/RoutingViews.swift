import EasyKit
import SwiftUI
import UR44Kit

// MARK: - Per-app routing panel

struct AppsPanel: View {
    @Environment(AppRouter.self) private var router
    @Environment(\.uiScale) private var s

    var body: some View {
        VStack(alignment: .leading, spacing: 6 * s) {
            HStack {
                Text("Send an app to a different mix, or just give it its own volume. macOS asks once for permission to capture system audio; without it a routed app stays silent.")
                    .font(.system(size: 9.5 * s)).foregroundStyle(EasyTokens.inkSecondary).frame(maxWidth: 520 * s, alignment: .leading)
                Spacer()
                Button("Reset app routes") {
                    for a in router.apps { router.setDestination(a.id, .system) }
                    router.stopAll()
                }
                .frame(width: 150 * s)
            }
            if router.apps.isEmpty {
                Text("No app is using audio right now. Apps appear here once they play something.").font(.system(size: 11 * s)).foregroundStyle(EasyTokens.inkSecondary)
            }
            ScrollView {
                VStack(spacing: 4 * s) { ForEach(router.apps) { app in row(app) } }
            }
            .frame(maxHeight: 130 * s)
        }
    }

    private func row(_ app: AppRouter.AudioApp) -> some View {
        let r = router.route(for: app.id), routed = r.destination != .system
        return HStack(spacing: 8 * s) {
            if let icon = app.icon { Image(nsImage: icon).resizable().frame(width: 20 * s, height: 20 * s) }
            VStack(alignment: .leading, spacing: 1) {
                Text(app.name).font(.system(size: 11 * s, weight: .medium)).foregroundStyle(EasyTokens.ink).lineLimit(1)
                if let e = router.errors[app.id] { Text(e).font(.system(size: 8.5 * s)).foregroundStyle(EasyTokens.danger).lineLimit(2) }
                else { Text(app.playing ? "playing" as LocalizedStringKey : "idle").font(.system(size: 8.5 * s)).foregroundStyle(app.playing ? EasyTokens.live : EasyTokens.inkSecondary) }
            }
            .frame(width: 170 * s, alignment: .leading)
            Segments(options: AppRouter.Destination.allCases.map(\.title), selection: r.destination.rawValue) {
                router.setDestination(app.id, AppRouter.Destination(rawValue: $0) ?? .system)
            }
            MixerVolumeSlider("Volume", volume: Binding(get: {
                100 * pow(10, r.gainDB / 20)
            }, set: { percent in
                // Keep the router's existing −40…+6 dB range and persist a finite gain.
                router.setGain(app.id, dB: min(6, 20 * log10(max(1, percent) / 100)))
                if !routed { router.setDestination(app.id, .mix1) }
            }), levelDB: 20 * log10(Double(router.levels[app.id] ?? 0)))
            .frame(width: 180 * s)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 6 * s).padding(.vertical, 3 * s)
        .background(RoundedRectangle(cornerRadius: 7 * s).fill(EasyTokens.surfaceTile))
    }
}

// MARK: - Routing overview

/// Signal-flow diagram of the UR44 as currently set. Click "PHONES 2" to switch its source and
/// "TO COMPUTER" to toggle loopback.
struct RoutingOverview: View {
    @Environment(MixerModel.self) private var model
    @Environment(\.uiScale) private var s

    private struct Node { let id: String; let title: String; let sub: String; let col: Int; let row: Double; let color: Color }
    private struct Edge { let from: String; let to: String; let on: Bool; let color: Color }

    private var nodes: [Node] {
        let p2 = model.value(.patchAuxPhoneOutput) == 0 ? String(localized: "from MIX 1") : String(localized: "from MIX 2")
        return [
            Node(id: "in12", title: "INPUT 1/2", sub: stripSub(0), col: 0, row: 0, color: EasyTokens.series4),
            Node(id: "in34", title: "INPUT 3/4", sub: stripSub(2), col: 0, row: 1, color: EasyTokens.series4),
            Node(id: "in56", title: "INPUT 5/6", sub: stripSub(4), col: 0, row: 2, color: EasyTokens.series4),
            Node(id: "pc1", title: "COMPUTER", sub: String(localized: "“Mix 1 L/R” output"), col: 0, row: 3, color: EasyTokens.inkSecondary),
            Node(id: "pc2", title: "COMPUTER", sub: String(localized: "“Mix 2 L/R” output"), col: 0, row: 4, color: EasyTokens.inkSecondary),
            Node(id: "pcfx", title: "COMPUTER", sub: String(localized: "“FX Bus L/R” output"), col: 0, row: 5, color: EasyTokens.inkSecondary),
            Node(id: "rev", title: "REV-X", sub: model.text(.fxRevType), col: 1, row: 4.6, color: EasyTokens.series3),
            Node(id: "mix1", title: "MIX 1", sub: String(localized: "master \(gainLabel(model.value(.masterMixBus1Level)))"), col: 2, row: 1, color: EasyTokens.series1),
            Node(id: "mix2", title: "MIX 2", sub: String(localized: "master \(gainLabel(model.value(.masterMixBus2Level)))"), col: 2, row: 3, color: EasyTokens.series2),
            Node(id: "main", title: "MAIN · LINE 1/2 · PHONES 1", sub: "", col: 3, row: 0.6, color: EasyTokens.series1),
            Node(id: "ph2", title: "PHONES 2", sub: String(localized: "\(p2) · click to switch"), col: 3, row: 2, color: EasyTokens.series5),
            Node(id: "line34", title: "LINE OUT 3/4", sub: "", col: 3, row: 3.4, color: EasyTokens.series2),
            Node(id: "rec", title: "TO COMPUTER", sub: model.value(.patchLoopbackMode) == 1 ? String(localized: "inputs + loopback · click") : String(localized: "inputs only · click for loopback"), col: 3, row: 5, color: EasyTokens.series4),
        ]
    }

    private func stripSub(_ ch: Int) -> String {
        let n = model.strip(for: ch).number
        return model.hasGuitarAmp(ch) ? String(localized: "guitar amp") : (n > 0 ? String(localized: "channel strip") : (model.isLinked(ch) ? String(localized: "stereo") : String(localized: "mono")))
    }

    private func anyOn(_ chs: [Int], mix: Int) -> Bool {
        chs.contains { model.value(mix == 0 ? .chSendMixBus1Onf : .chSendMixBus2Onf, $0) == 1 && model.value(mix == 0 ? .chSendMixBus1Level : .chSendMixBus2Level, $0) > 0 }
    }
    private func anyRev(_ chs: [Int]) -> Bool { chs.contains { model.value(.chSendFxBusOnf, $0) == 1 && model.value(.chSendFxBusLevel, $0) > 0 } }

    private var edges: [Edge] {
        var e: [Edge] = []
        for (id, chs) in [("in12", [0, 1]), ("in34", [2, 3]), ("in56", [4, 5])] {
            e.append(Edge(from: id, to: "mix1", on: anyOn(chs, mix: 0), color: EasyTokens.series1))
            e.append(Edge(from: id, to: "mix2", on: anyOn(chs, mix: 1), color: EasyTokens.series2))
            e.append(Edge(from: id, to: "rev", on: anyRev(chs), color: EasyTokens.series3))
            e.append(Edge(from: id, to: "rec", on: true, color: EasyTokens.series4))
        }
        e.append(Edge(from: "pc1", to: "mix1", on: model.value(.dawSendMixBus1Onf) == 1 && model.value(.dawSendMixBus1Level) > 0, color: EasyTokens.series1))
        e.append(Edge(from: "pc2", to: "mix2", on: model.value(.dawSendMixBus2Onf) == 1 && model.value(.dawSendMixBus2Level) > 0, color: EasyTokens.series2))
        e.append(Edge(from: "pcfx", to: "rev", on: true, color: EasyTokens.series3))
        let revOn = model.value(.fxRevBypass) == 0
        e.append(Edge(from: "rev", to: "mix1", on: revOn && model.value(.fxRevMixBus1Onf) == 1 && model.value(.fxRevBus1Level) > 0, color: EasyTokens.series3))
        e.append(Edge(from: "rev", to: "mix2", on: revOn && model.value(.fxRevMixBus2Onf) == 1 && model.value(.fxRevBus2Level) > 0, color: EasyTokens.series3))
        let m1 = model.value(.masterMixBus1Onf) == 1 && model.value(.masterMixBus1Level) > 0, m2 = model.value(.masterMixBus2Onf) == 1 && model.value(.masterMixBus2Level) > 0
        e.append(Edge(from: "mix1", to: "main", on: m1, color: EasyTokens.series1))
        e.append(Edge(from: "mix2", to: "line34", on: m2, color: EasyTokens.series2))
        let p2 = model.value(.patchAuxPhoneOutput)
        e.append(Edge(from: p2 == 0 ? "mix1" : "mix2", to: "ph2", on: p2 == 0 ? m1 : m2, color: EasyTokens.series5))
        if model.value(.patchLoopbackMode) == 1 { e.append(Edge(from: "mix1", to: "rec", on: true, color: EasyTokens.series4)) }
        return e
    }

    private func rect(_ n: Node, _ size: CGSize) -> CGRect {
        let colX: [CGFloat] = [0.0, 0.30, 0.50, 0.72], w: [CGFloat] = [0.21, 0.13, 0.15, 0.28]
        let rowH = size.height / 6
        return CGRect(x: colX[n.col] * size.width, y: CGFloat(n.row) * rowH + 2 * s, width: w[n.col] * size.width, height: rowH - 5 * s)
    }

    var body: some View {
        let ns = nodes, es = edges
        VStack(alignment: .leading, spacing: 4 * s) {
            GeometryReader { geo in
                Canvas { ctx, size in
                    let rects = Dictionary(uniqueKeysWithValues: ns.map { ($0.id, rect($0, size)) })
                    for pass in [false, true] {                // inactive paths first, active on top
                        for e in es where e.on == pass {
                            guard let a = rects[e.from], let b = rects[e.to] else { continue }
                            let p0 = CGPoint(x: a.maxX, y: a.midY), p1 = CGPoint(x: b.minX, y: b.midY), dx = (p1.x - p0.x) * 0.5
                            let path = Path { p in p.move(to: p0); p.addCurve(to: p1, control1: CGPoint(x: p0.x + dx, y: p0.y), control2: CGPoint(x: p1.x - dx, y: p1.y)) }
                            if e.on {
                                var g = ctx; g.addFilter(.shadow(color: e.color.opacity(0.8), radius: 2.5 * s))
                                g.stroke(path, with: .color(e.color.opacity(0.9)), style: StrokeStyle(lineWidth: 1.5 * s, lineCap: .round))
                            } else {
                                ctx.stroke(path, with: .color(.white.opacity(0.10)), style: StrokeStyle(lineWidth: 1 * s, lineCap: .round, dash: [3 * s, 3 * s]))
                            }
                        }
                    }
                    for n in ns {
                        let r = rects[n.id]!, shape = Path(roundedRect: r, cornerRadius: 5 * s)
                        ctx.fill(shape, with: .color(EasyTokens.surfaceTile))
                        ctx.stroke(shape, with: .color(n.color.opacity(0.8)), lineWidth: 1)
                        ctx.fill(Path(roundedRect: CGRect(x: r.minX, y: r.minY, width: 3 * s, height: r.height), cornerRadius: 1.5 * s), with: .color(n.color))
                        let hasSub = !n.sub.isEmpty
                        ctx.draw(Text(n.title).font(.system(size: 8.5 * s, weight: .bold, design: .rounded)).foregroundStyle(EasyTokens.ink),
                                 at: CGPoint(x: r.minX + 8 * s, y: r.midY - (hasSub ? 5 * s : 0)), anchor: .leading)
                        if hasSub { ctx.draw(Text(n.sub).font(.system(size: 7.5 * s)).foregroundStyle(EasyTokens.inkSecondary), at: CGPoint(x: r.minX + 8 * s, y: r.midY + 5.5 * s), anchor: .leading) }
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture { pt in
                    for n in ns where rect(n, geo.size).contains(pt) {
                        if n.id == "ph2" { model.set(.patchAuxPhoneOutput, 0, 1 - model.value(.patchAuxPhoneOutput)) }
                        if n.id == "rec" { model.toggleLoopback() }
                    }
                }
            }
            .frame(height: 168 * s)
            Text("Bright lines carry signal with the current settings; dashed lines are muted or turned down. Which physical outputs each mix feeds, and that loopback takes MIX 1, are assumptions from the UR44 manual and have not been measured.")
                .font(.system(size: 8.5 * s)).foregroundStyle(EasyTokens.inkSecondary)
        }
        .accessibilityLabel("Routing overview")
    }
}
