import Foundation

enum StateDumpError: Error, CustomStringConvertible {
    case empty
    var description: String { "state dump holds no parameters" }
}

/// A session with a UR44: handshake, state readback, parameter writes, meters.
/// All callbacks are delivered on the main queue; call every method on the main queue.
///
/// Safety rules: nothing but the handshake is sent before the first state dump parses, and no
/// parameter is written while the last dump failed to parse (a resync that parses lifts it).
/// Each `connect()` starts a new session; retries, timers and messages from an older one are ignored.
public final class UR44Device {
    public enum Failure: Equatable, Sendable {
        case deviceNotFound
        /// The UR44 is on USB but its control port never appeared (Yamaha Steinberg USB driver missing).
        case driverMissing
        /// The control port is there, but the UR44 did not answer (another editor holds it).
        case noAnswer
        /// A state dump could not be read; writes are blocked until one parses.
        case unreadableState(String)
        case midi(String, Int32)
    }
    public enum Status: Equatable, Sendable { case connecting, ready, failed(Failure) }

    /// Firmware (MAIN) versions this app was tested with.
    public static let testedFirmware: Set<String> = ["V2.12"]

    public var onStatus: ((Status) -> Void)?
    public var onState: ((StateDump) -> Void)?
    public var onMeters: (([Int]) -> Void)?
    public var onVersion: ((String, String) -> Void)?
    /// Called for every message sent or received when set (for logging/diagnostics).
    public var onTraffic: ((_ outgoing: Bool, _ bytes: [UInt8]) -> Void)?

    public typealias LinkFactory = (_ location: UInt32?, _ onMessage: @escaping ([UInt8]) -> Void) throws -> MessageLink

    private let makeLink: LinkFactory
    private let retryDelay: TimeInterval
    private let location: UInt32?
    private var link: MessageLink?
    private var probeTimer: DispatchSourceTimer?
    private var probesSent = 0
    private var handshakeDone = false
    private var gotState = false
    /// True while the last state dump parsed; parameter writes need it.
    public private(set) var writable = false
    private var connectAttempts = 0
    private var session = 0
    /// The mix the meters follow; a choice made before the state is known is kept and sent once it is.
    private var meterMix: Int

    /// `meterMix`: which mix the DAW/master meters follow at start (0 = MIX 1, 1 = MIX 2).
    /// `location`: the USB location of the UR44 to open (nil = the first one).
    public init(meterMix: Int = 0, location: UInt32? = nil, retryDelay: TimeInterval = 0.5,
                link: @escaping LinkFactory = { try Transport(location: $0, onMessage: $1) }) {
        self.meterMix = meterMix; self.location = location; self.retryDelay = retryDelay; makeLink = link
    }

    public func connect() {
        reset()
        onStatus?(.connecting)
        openLink(session)
    }

    /// The control port only appears once the MIDI server has loaded the Yamaha driver, which can take
    /// a few seconds when no other MIDI client was running. Retry briefly (about 6 s) before giving up.
    private func openLink(_ s: Int) {
        guard s == session else { return }
        do {
            link = try makeLink(location) { [weak self] m in
                DispatchQueue.main.async { guard let self, self.session == s else { return }; self.receive(m) }
            }
        } catch Transport.TransportError.controlPortNotFound where connectAttempts < 12 {
            connectAttempts += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + retryDelay) { [weak self] in self?.openLink(s) }
            return
        } catch let e as Transport.TransportError {
            switch e {
            case .deviceNotFound: fail(.deviceNotFound)
            case .controlPortNotFound: fail(.driverMissing)
            case .midi(let what, let st): fail(.midi(what, st))
            }
            return
        } catch {
            fail(.midi("\(error)", 0)); return
        }
        send(SysEx.hello)
        // The editor polls until the device answers, then announces itself.
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + retryDelay, repeating: retryDelay / 2)
        t.setEventHandler { [weak self] in
            guard let self, self.session == s else { return }
            if self.handshakeDone { self.probeTimer?.cancel(); return }
            self.probesSent += 1
            if self.probesSent > 20 { self.probeTimer?.cancel(); self.fail(.noAnswer); return }
            self.send(SysEx.editorProbe)
        }
        t.resume(); probeTimer = t
    }

    /// After the handshake the device must send its state dump; ask again a few times, then give up
    /// instead of staying on "connecting" for ever.
    private func watchForState(_ s: Int) {
        var asked = 0
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + retryDelay * 2, repeating: retryDelay * 2)
        t.setEventHandler { [weak self] in
            guard let self, self.session == s else { return }
            if self.gotState { self.probeTimer?.cancel(); self.probeTimer = nil; return }
            asked += 1
            if asked > 4 { self.probeTimer?.cancel(); self.probeTimer = nil; self.fail(.noAnswer); return }
            self.send(SysEx.requestState)
        }
        t.resume(); probeTimer = t
    }

    private func fail(_ f: Failure) { onStatus?(.failed(f)) }

    /// Ends the session politely (meters off).
    public func disconnect() {
        if link != nil && handshakeDone { send(SysEx.metersOff) }
        reset()
    }

    /// The UR44 went away: drop the session without sending anything.
    public func linkLost() { reset() }

    private func reset() {
        session += 1
        probeTimer?.cancel(); probeTimer = nil
        link?.close(); link = nil
        probesSent = 0; connectAttempts = 0
        handshakeDone = false; gotState = false; writable = false
    }

    public func set(_ param: Param, index: Int = 0, value: Int) {
        guard writable else { return }
        send(SysEx.setParam(id: param.rawValue, index: index, value: value))
    }

    /// Send an arbitrary, already framed message (diagnostics).
    public func sendRaw(_ bytes: [UInt8]) { if writable { send(bytes) } }

    /// Ask the device for its complete state again (answers via `onState`).
    public func requestState() { if handshakeDone { send(SysEx.requestState) } }

    public func setMeterMix(_ mix: Int) {
        meterMix = mix
        set(.patchDawMeter, value: mix); set(.patchMasterMeter, value: mix)
    }

    private func send(_ bytes: [UInt8]) {
        guard let link else { return }
        onTraffic?(true, bytes)
        link.send(bytes)
    }

    private func receive(_ m: [UInt8]) {
        let msg = SysEx.parse(m)
        if case .meters = msg {} else { onTraffic?(false, m) }
        switch msg {
        case .editorProbeReply:
            guard !handshakeDone else { return }
            handshakeDone = true
            probeTimer?.cancel(); probeTimer = nil
            send(SysEx.editorProbeAck)
            send(SysEx.identify())
            send(SysEx.requestState)
            send(SysEx.requestVersion)
            send(SysEx.metersOn)
            watchForState(session)
        case .stateDump(let raw):
            guard handshakeDone else { return }
            probeTimer?.cancel(); probeTimer = nil   // the device answered; a bad dump is reported below
            do {
                let dump = try StateDump(sysex: raw)
                // A dump that frames correctly but holds no parameter data tells nothing about the mixer: never write.
                guard dump.dataSize > 0, dump.values.values.contains(where: { !$0.isEmpty }) else { throw StateDumpError.empty }
                let wasWritable = writable
                writable = true
                onState?(dump)
                gotState = true
                // The first write, only once the state is known; again after an unreadable dump, which blocked
                // any meter-mix choice made meanwhile.
                if !wasWritable { setMeterMix(meterMix) }
                if !wasWritable { onStatus?(.ready) }
            } catch {
                writable = false
                fail(.unreadableState("\(error)"))
            }
        case .meters(let v): onMeters?(v)
        case .version(let boot, let main): onVersion?(boot, main)
        case .paramChange, .other: break
        }
    }
}
