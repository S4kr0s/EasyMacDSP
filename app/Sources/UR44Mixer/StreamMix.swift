import AVFoundation
import AppKit
import AudioToolbox
import CoreAudio
import EasyKit
import Observation
import SwiftUI

/// Stream mix: a second, independent mix (UR44 inputs plus chosen apps) played into a virtual audio device.
@MainActor @Observable final class StreamMix {
    struct Config: Codable, Equatable {
        var outputUID = "", inputPairs: [Bool] = [true, false, false], inputGainDB: [Double] = [0, 0, 0]
        var apps: [String: Double] = [:], userChoseOutput: Bool? = nil
    }
    struct OutputDevice: Identifiable, Equatable { let id, name: String }

    private(set) var config: Config
    var running = false
    private(set) var error: String?
    private(set) var level: Float = 0
    private(set) var outputs: [OutputDevice] = []
    private(set) var starting = false
    var resumeWhenBack = false
    var paused = true
    weak var router: AppRouter?

    @ObservationIgnored private var engine: CoreAudioTapEngine?
    @ObservationIgnored private var activeTopology: (outputUID: String, pairs: [Bool], appIDs: [String])?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var windowVisible = true
    @ObservationIgnored private var panelVisible = false
    @ObservationIgnored private var recovery = 0
    @ObservationIgnored private var recovering: Int?
    @ObservationIgnored private var startRequest = 0
    @ObservationIgnored private let preferredUID: String
    @ObservationIgnored private let box: DefaultsBox<Config>
    let title: String

    var listOutputs: () -> [OutputDevice] = CA.virtualOutputs
    var requestAccess: (@escaping @Sendable (Bool) -> Void) -> Void = { AVCaptureDevice.requestAccess(for: .audio, completionHandler: $0) }
    var ur44Listed: () -> Bool = { CA.ur44Device() != nil }
    var open: (StreamMix) -> Void = { $0.restart() }

    init(title: String, key: String, preferredUID: String, defaults: UserDefaults = .standard) {
        self.title = title; self.preferredUID = preferredUID
        box = DefaultsBox(key: key, default: Config(), defaults: defaults); config = box.value
    }

    func listOutputsAgain() {
        outputs = listOutputs()
        guard config.outputUID.isEmpty, !running, recovering == nil,
              let pick = outputs.first(where: { $0.id == preferredUID }) ?? outputs.first else { return }
        config.outputUID = pick.id
    }
    func refreshOutputs() { applyOutputs(listOutputs()) }
    func applyOutputs(_ fresh: [OutputDevice]) {
        outputs = fresh
        guard recovering == nil, !running, !resumeWhenBack, !starting else { return }
        let avail = outputs.contains { $0.id == config.outputUID }
        if let own = outputs.first(where: { $0.id == preferredUID }), config.userChoseOutput != true || !avail { config.outputUID = own.id }
        else if !avail, let first = outputs.first { config.outputUID = first.id }
    }

    func audioSystemRestarted(wait: Duration = .seconds(10)) async {
        let was = config.outputUID
        guard running else { refreshOutputs(); return }
        recovery += 1; let mine = recovery; recovering = mine
        let clock = ContinuousClock(), end = clock.now + wait
        while !listOutputs().contains(where: { $0.id == was }) || !ur44Listed(), clock.now < end { try? await Task.sleep(for: .milliseconds(250)) }
        guard recovery == mine else { return }
        recovering = nil; refreshOutputs()
        guard running else { return }
        if outputs.contains(where: { $0.id == was }) { config.outputUID = was; open(self); return }
        stop(); refreshOutputs()
        error = String(localized: "The virtual output device is not available. Install or enable a loopback driver such as BlackHole.")
    }

    private func endRecovery() { recovery += 1; recovering = nil }

    func update(_ change: (inout Config) -> Void) {
        let output = config.outputUID
        change(&config); box.set(config)
        if recovering != nil, config.outputUID == output { return }
        endRecovery()
        guard running else { return }
        let appIDs = (router?.apps ?? []).compactMap { config.apps[$0.id] != nil ? $0.id : nil }
        if let engine, let t = activeTopology, t.outputUID == config.outputUID, t.pairs == config.inputPairs, t.appIDs == appIDs {
            var idx = 0
            for i in 0..<min(3, config.inputPairs.count) where config.inputPairs[i] {
                engine.setGain(at: idx, Float(pow(10, (i < config.inputGainDB.count ? config.inputGainDB[i] : 0) / 20))); idx += 1
            }
            for id in appIDs { engine.setGain(at: idx, Float(pow(10, (config.apps[id] ?? 0) / 20))); idx += 1 }
            return
        }
        open(self)
    }

    var pending: Bool { !running && (starting || resumeWhenBack) }
    func toggle() { running || pending ? stop() : start() }

    func start() {
        endRecovery(); listOutputsAgain(); error = nil
        guard !paused else { resumeWhenBack = true; return }
        starting = true; startRequest += 1; let req = startRequest
        requestAccess { granted in
            DispatchQueue.main.async { MainActor.assumeIsolated {
                guard self.starting, req == self.startRequest else { return }
                guard granted else { self.starting = false; self.error = String(localized: "Microphone access was not allowed (System Settings > Privacy & Security > Microphone)."); return }
                self.openWhenListed(req, tries: 0)
            } }
        }
    }

    private func openWhenListed(_ req: Int, tries: Int) {
        guard starting, req == startRequest else { return }
        if ur44Listed() || tries >= 40 { starting = false; listOutputsAgain(); open(self); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in MainActor.assumeIsolated { self?.openWhenListed(req, tries: tries + 1) } }
    }

    func stop() { endRecovery(); resumeWhenBack = false; halt() }
    func suspend() { paused = true; if running || starting { resumeWhenBack = true }; halt() }
    func flush() { box.flush() }
    func setWindowVisible(_ v: Bool) { guard v != windowVisible else { return }; windowVisible = v; syncMetering() }
    func setPanelVisible(_ v: Bool) { guard v != panelVisible else { return }; panelVisible = v; syncMetering() }

    private func syncMetering() {
        let active = running && windowVisible && panelVisible
        engine?.setMeterEnabled(active)
        if active {
            if timer == nil { timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.level = self?.engine?.takePeak() ?? 0 } } }
        } else { timer?.invalidate(); timer = nil; if level != 0 { level = 0 } }
    }

    private func halt() { starting = false; engine?.stop(); engine = nil; activeTopology = nil; running = false; level = 0; timer?.invalidate(); timer = nil }

    private func restart() {
        engine?.stop(); engine = nil; activeTopology = nil
        do {
            guard let out = CA.devices().first(where: { CA.string($0, kAudioDevicePropertyDeviceUID) == config.outputUID }) else {
                throw AppRouter.RouteError(description: String(localized: "The virtual output device is not available. Install or enable a loopback driver such as BlackHole."))
            }
            guard let ur44 = CA.ur44Device(), let ur44UID = CA.string(ur44, kAudioDevicePropertyDeviceUID) else {
                throw AppRouter.RouteError(description: String(localized: "UR44 audio device not found"))
            }
            let outIn = CA.channels(out, input: true), urIn = CA.channels(ur44, input: true)
            var chs: [Int] = [], gains: [Float] = [], specs: [CoreAudioTapEngine.TapSpec] = [], appIDs: [String] = []
            for i in 0..<min(3, config.inputPairs.count) where config.inputPairs[i] {
                chs.append(outIn + i * 2); gains.append(Float(pow(10, (i < config.inputGainDB.count ? config.inputGainDB[i] : 0) / 20)))
            }
            var nextCh = outIn + urIn
            for a in router?.apps ?? [] where !a.processObjects.isEmpty {
                guard let db = config.apps[a.id] else { continue }
                specs.append(.init(processes: a.processObjects, name: "EasyMacDSP stream: \(a.name)", muted: false) { st in String(localized: "Could not capture \(a.name) (\(st))") })
                chs.append(nextCh); gains.append(Float(pow(10, db / 20))); appIDs.append(a.id); nextCh += 2
            }
            let chTable = chs
            engine = try CoreAudioTapEngine(
                name: "EasyMacDSP stream mix", uidPrefix: "local.ur44mixer.stream.", mainSubDeviceUID: config.outputUID, subDevices: [(config.outputUID, false), (ur44UID, true)],
                tapSpecs: specs, scratchCount: 2 * 16384, initialGains: gains,
                aggregateError: { st in String(localized: "Could not create the stream device (\(st))") },
                startError: { st in String(localized: "Could not start the stream mix (\(st))") }) { input, output, scratch, gBuf, peak, meterOn in
                    guard let scratch, let first = output.first, let dst = first.mData?.assumingMemoryBound(to: Float32.self), first.mNumberChannels >= 1 else { return }
                    let outCh = Int(first.mNumberChannels), frames = min(16384, Int(first.mDataByteSize) / (4 * outCh))
                    memset(scratch, 0, frames * 8)
                    var base = 0
                    for b in input {
                        let n = Int(b.mNumberChannels); guard n > 0, let src = b.mData?.assumingMemoryBound(to: Float32.self) else { base += n; continue }
                        let f = min(frames, Int(b.mDataByteSize) / (4 * n))
                        for idx in 0..<chTable.count {
                            let g = gBuf.map { Float(bitPattern: $0[idx].load(ordering: .relaxed)) } ?? 1; guard g != 0 else { continue }
                            for side in 0..<2 {
                                let c = chTable[idx] + side - base; guard c >= 0, c < n else { continue }
                                for i in 0..<f { scratch[i * 2 + side] += src[i * n + c] * g }
                            }
                        }
                        base += n
                    }
                    var pk: Float = 0
                    for i in 0..<frames {
                        let l = max(-1, min(1, scratch[i * 2])), r = max(-1, min(1, scratch[i * 2 + 1]))
                        dst[i * outCh] = l; if outCh > 1 { dst[i * outCh + 1] = r }
                        if meterOn { pk = max(pk, abs(l), abs(r)) }
                    }
                    if meterOn && pk > 0 { peak.updateMax(pk) }
                }
            activeTopology = (config.outputUID, config.inputPairs, appIDs); running = true; syncMetering()
        } catch { self.error = "\(error)"; running = false }
    }
}

@MainActor @Observable final class StreamMixes {
    let mixes: [StreamMix]
    init(defaults: UserDefaults = .standard) {
        mixes = [StreamMix(title: String(localized: "Stream Mix"), key: "streamMix", preferredUID: "local.ur44mixer.virtual.stream", defaults: defaults),
                 StreamMix(title: String(localized: "Chat Mix"), key: "streamMix2", preferredUID: "local.ur44mixer.virtual.chat", defaults: defaults)]
    }
    func refreshAllOutputs() { let shared = CA.virtualOutputs(); mixes.forEach { $0.applyOutputs(shared) } }
    func setWindowVisible(_ v: Bool) { mixes.forEach { $0.setWindowVisible(v) } }
    func setPanelVisible(_ v: Bool) { mixes.forEach { $0.setPanelVisible(v) } }
    func stopAll() { mixes.forEach { $0.stop() } }
    func flushAll() { mixes.forEach { $0.flush() } }
    func audioSystemRestarted(wait: Duration = .seconds(10)) async { await withTaskGroup(of: Void.self) { g in for m in mixes { g.addTask { await m.audioSystemRestarted(wait: wait) } } } }
    func suspend() { mixes.forEach { $0.suspend() } }
    func resume() { mixes.forEach { $0.paused = false }; mixes.filter(\.resumeWhenBack).forEach { $0.resumeWhenBack = false; $0.start() } }
}

struct StreamPanel: View {
    @Environment(StreamMixes.self) private var all
    @Environment(AppRouter.self) private var router
    @Environment(\.uiScale) private var s
    @AppStorage("streamPanelSelection") private var selection = 0

    var body: some View {
        let idx = min(max(0, selection), max(0, all.mixes.count - 1))
        VStack(alignment: .leading, spacing: 8 * s) {
            if !all.mixes.isEmpty {
                Segments(options: all.mixes.map { $0.title + ($0.running ? " ●" : "") }, selection: idx) { selection = $0 }
                StreamMixEditor(stream: all.mixes[idx])
            }
        }
        .onAppear { if all.mixes.allSatisfy({ $0.outputs.isEmpty }) { all.refreshAllOutputs() }; all.setPanelVisible(true); router.setStreamPanelVisible(true) }
        .onDisappear { all.setPanelVisible(false); router.setStreamPanelVisible(false) }
    }
}

struct StreamMixEditor: View {
    let stream: StreamMix
    @Environment(AppRouter.self) private var router
    @Environment(\.uiScale) private var s

    var body: some View {
        HStack(alignment: .top, spacing: 16 * s) {
            EditorGroup(stream.title) {
                LEDButton(label: stream.running ? String(localized: "ON") : stream.pending ? String(localized: "WAIT") : String(localized: "START"), isOn: stream.running || stream.pending, help: String(localized: "Send the stream mix to the virtual device")) { stream.toggle() }.frame(width: 170 * s)
                if stream.outputs.isEmpty {
                    Text("No virtual audio device found. Install the virtual devices in Setup, or a loopback driver such as BlackHole.").font(.system(size: 9.5 * s)).foregroundStyle(EasyTokens.warn).frame(width: 170 * s, alignment: .leading)
                    Button("Look for devices again") { stream.listOutputsAgain() }.controlSize(.small)
                } else {
                    Menu {
                        ForEach(stream.outputs) { o in Button(o.name) { stream.update { $0.outputUID = o.id; $0.userChoseOutput = true } } }
                        Divider(); Button("Look for devices again") { stream.refreshOutputs() }
                    } label: {
                        Text(stream.outputs.first { $0.id == stream.config.outputUID }.map { LocalizedStringKey("to \($0.name)") } ?? "choose device").font(.system(size: 10 * s, weight: .medium)).foregroundStyle(EasyTokens.ink)
                            .padding(.horizontal, 8 * s).frame(width: 170 * s, height: 20 * s, alignment: .leading).background(RoundedRectangle(cornerRadius: 5 * s).fill(EasyTokens.groove))
                    }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                    Text("In OBS, Discord or Zoom choose that device as the microphone.").font(.system(size: 9 * s)).foregroundStyle(EasyTokens.inkSecondary).frame(width: 170 * s, alignment: .leading)
                }
                EasyKit.Meter(decibels: 20 * log10(Double(stream.level))).frame(width: 170 * s, height: 5 * s).accessibilityLabel("Stream mix level")
                if let e = stream.error { Text(e).font(.system(size: 9 * s)).foregroundStyle(EasyTokens.danger).frame(width: 170 * s, alignment: .leading) }
            }
            EditorGroup(String(localized: "UR44 inputs")) {
                HStack(spacing: 6 * s) {
                    ForEach(0..<3, id: \.self) { i in
                        let pairOn = i < stream.config.inputPairs.count ? stream.config.inputPairs[i] : false
                        let gainDB = i < stream.config.inputGainDB.count ? stream.config.inputGainDB[i] : 0
                        VStack(spacing: 4 * s) {
                            LEDButton(label: "IN \(i * 2 + 1)/\(i * 2 + 2)", isOn: pairOn, help: String(localized: "Include these inputs (as recorded, including loopback if it is on)")) {
                                stream.update { if i < $0.inputPairs.count { $0.inputPairs[i].toggle() } }
                            }.frame(width: 58 * s)
                            ParameterKnob(value: Int(gainDB), range: -40...12, resetTo: 0, title: String(localized: "Gain"), text: MetricFormat.value(gainDB, .decibels)) { v in
                                stream.update { if i < $0.inputGainDB.count { $0.inputGainDB[i] = Double(v) } }
                            }
                        }
                    }
                }
            }
            EditorGroup(String(localized: "Apps in the stream")) {
                if router.apps.isEmpty { Text("Apps appear here once they play audio.").font(.system(size: 10 * s)).foregroundStyle(EasyTokens.inkSecondary) }
                ScrollView {
                    VStack(alignment: .leading, spacing: 3 * s) {
                        ForEach(router.apps) { app in
                            let on = stream.config.apps[app.id] != nil
                            HStack(spacing: 6 * s) {
                                LEDButton(label: on ? String(localized: "IN STREAM") : String(localized: "ADD"), isOn: on, help: String(localized: "Include this app in the stream mix (you keep hearing it as before)")) {
                                    stream.update { $0.apps[app.id] = on ? nil : 0 }
                                }.frame(width: 70 * s)
                                if let icon = app.icon { Image(nsImage: icon).resizable().frame(width: 16 * s, height: 16 * s) }
                                Text(app.name).font(.system(size: 10.5 * s)).foregroundStyle(EasyTokens.ink).lineLimit(1).frame(width: 150 * s, alignment: .leading)
                                if on {
                                    ParameterKnob(value: Int(stream.config.apps[app.id] ?? 0), range: -40...12, resetTo: 0, title: String(localized: "Gain"), text: MetricFormat.value(stream.config.apps[app.id] ?? 0, .decibels)) { v in
                                        stream.update { $0.apps[app.id] = Double(v) }
                                    }
                                }
                            }
                        }
                    }
                }.frame(maxHeight: 96 * s)
            }
        }
    }
}
