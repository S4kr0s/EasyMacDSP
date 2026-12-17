import Foundation

enum StateDumpError: Error, CustomStringConvertible { case empty; var description: String { "state dump holds no parameters" } }

/// A session with a UR44: handshake, state readback, parameter writes, meters.
/// Safety invariant: nothing but the handshake is sent before the first valid StateDump parses (`writable`).
public final class UR44Device {
    public enum Failure: Equatable, Sendable { case deviceNotFound, driverMissing, noAnswer, unreadableState(String), midi(String, Int32) }
    public enum Status: Equatable, Sendable { case connecting, ready, failed(Failure) }
    public static let testedFirmware: Set<String> = ["V2.12"]

    public var onStatus: ((Status) -> Void)?, onState: ((StateDump) -> Void)?, onMeters: (([Int]) -> Void)?
    public var onVersion: ((String, String) -> Void)?, onTraffic: ((_ outgoing: Bool, _ bytes: [UInt8]) -> Void)?
    public typealias LinkFactory = (_ location: UInt32?, _ onMessage: @escaping ([UInt8]) -> Void) throws -> MessageLink

    private let makeLink: LinkFactory, retryDelay: TimeInterval, location: UInt32?
    private var link: MessageLink?, probeTimer: DispatchSourceTimer?
    private var probesSent = 0, connectAttempts = 0, session = 0, meterMix: Int, handshakeDone = false, gotState = false
    public private(set) var writable = false, metersEnabled = true

    public init(meterMix: Int = 0, location: UInt32? = nil, retryDelay: TimeInterval = 0.5,
                link: @escaping LinkFactory = { try Transport(location: $0, onMessage: $1) }) {
        self.meterMix = meterMix; self.location = location; self.retryDelay = retryDelay; makeLink = link
    }

    public func connect() { reset(); onStatus?(.connecting); openLink(session) }
    public func disconnect() { if link != nil && handshakeDone && metersEnabled { send(SysEx.metersOff) }; reset() }
    public func linkLost() { reset() }

    private func openLink(_ s: Int) {
        guard s == session else { return }
        do {
            link = try makeLink(location) { [weak self] m in DispatchQueue.main.async { guard let self, self.session == s else { return }; self.receive(m) } }
        } catch Transport.TransportError.controlPortNotFound where connectAttempts < 12 {
            connectAttempts += 1; DispatchQueue.main.asyncAfter(deadline: .now() + retryDelay) { [weak self] in self?.openLink(s) }; return
        } catch let e as Transport.TransportError {
            switch e {
            case .deviceNotFound: onStatus?(.failed(.deviceNotFound))
            case .controlPortNotFound: onStatus?(.failed(.driverMissing))
            case .midi(let what, let st): onStatus?(.failed(.midi(what, st)))
            }
            return
        } catch { onStatus?(.failed(.midi("\(error)", 0))); return }
        send(SysEx.hello)
        scheduleTimer(after: retryDelay, every: retryDelay / 2, session: s) {
            if self.handshakeDone { self.stopTimer(); return }
            self.probesSent += 1
            if self.probesSent > 20 { self.stopTimer(); self.onStatus?(.failed(.noAnswer)); return }
            self.send(SysEx.editorProbe)
        }
    }

    private func watchForState(_ s: Int) {
        var asked = 0
        scheduleTimer(after: retryDelay * 2, every: retryDelay * 2, session: s) {
            if self.gotState { self.stopTimer(); return }
            asked += 1
            if asked > 4 { self.stopTimer(); self.onStatus?(.failed(.noAnswer)); return }
            self.send(SysEx.requestState)
        }
    }

    private func scheduleTimer(after: TimeInterval, every: TimeInterval, session s: Int, _ body: @escaping () -> Void) {
        stopTimer()
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + after, repeating: every)
        t.setEventHandler { [weak self] in guard let self, self.session == s else { return }; body() }
        t.resume(); probeTimer = t
    }
    private func stopTimer() { probeTimer?.cancel(); probeTimer = nil }
    private func reset() { session += 1; stopTimer(); link?.close(); link = nil; probesSent = 0; connectAttempts = 0; handshakeDone = false; gotState = false; writable = false }

    public func setMetersEnabled(_ enabled: Bool) { guard enabled != metersEnabled else { return }; metersEnabled = enabled; if handshakeDone { send(enabled ? SysEx.metersOn : SysEx.metersOff) } }
    public func set(_ param: Param, index: Int = 0, value: Int) { guard writable else { return }; send(SysEx.setParam(id: param.rawValue, index: index, value: value)) }
    public func sendRaw(_ bytes: [UInt8]) { if writable { send(bytes) } }
    public func requestState() { if handshakeDone { send(SysEx.requestState) } }
    public func setMeterMix(_ mix: Int) { meterMix = mix; set(.patchDawMeter, value: mix); set(.patchMasterMeter, value: mix) }
    private func send(_ bytes: [UInt8]) { guard let link else { return }; onTraffic?(true, bytes); link.send(bytes) }

    private func receive(_ m: [UInt8]) {
        let msg = SysEx.parse(m)
        if case .meters = msg {} else { onTraffic?(false, m) }
        switch msg {
        case .editorProbeReply:
            guard !handshakeDone else { return }
            handshakeDone = true; stopTimer()
            send(SysEx.editorProbeAck); send(SysEx.identify()); send(SysEx.requestState); send(SysEx.requestVersion)
            if metersEnabled { send(SysEx.metersOn) }
            watchForState(session)
        case .stateDump(let raw):
            guard handshakeDone else { return }
            stopTimer()
            do {
                let dump = try StateDump(sysex: raw)
                guard dump.dataSize > 0, dump.values.values.contains(where: { !$0.isEmpty }) else { throw StateDumpError.empty }
                let wasWritable = writable
                writable = true; onState?(dump); gotState = true
                if !wasWritable { setMeterMix(meterMix); onStatus?(.ready) }
            } catch { writable = false; onStatus?(.failed(.unreadableState("\(error)"))) }
        case .meters(let v): if metersEnabled { onMeters?(v) }
        case .version(let boot, let main): onVersion?(boot, main)
        case .paramChange, .other: break
        }
    }
}
