import AudioToolbox
import CoreAudio
import Foundation
import Synchronization

// MARK: - Debounced, dirty-checked UserDefaults persistence

/// Coalesces rapid Codable updates (e.g. slider/knob drags) into a single UserDefaults write and skips unchanged values.
@MainActor
final class DefaultsBox<T: Codable & Equatable> {
    private let key: String, defaults: UserDefaults, delay: Duration
    private var lastSaved: T, pending: T?, task: Task<Void, Never>?
    private(set) var value: T, writeCount = 0

    init(key: String, default fallback: T, defaults: UserDefaults = .standard, delay: Duration = .milliseconds(350)) {
        self.key = key; self.defaults = defaults; self.delay = delay
        let decoded = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) } ?? fallback
        value = decoded; lastSaved = decoded
    }

    func set(_ newValue: T, immediate: Bool = false) {
        guard newValue != value else { return }
        value = newValue
        if immediate { task?.cancel(); task = nil; pending = nil; writeIfDirty(newValue); return }
        pending = newValue; task?.cancel()
        task = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: self.delay)
            if !Task.isCancelled { self.flush() }
        }
    }

    func flush() { task?.cancel(); task = nil; guard let next = pending else { return }; pending = nil; writeIfDirty(next) }

    private func writeIfDirty(_ candidate: T) {
        guard candidate != lastSaved, let data = try? JSONEncoder().encode(candidate) else { return }
        defaults.set(data, forKey: key); lastSaved = candidate; writeCount += 1
    }
}

// MARK: - Lock-free atomics for real-time audio / main-thread sharing

final class AtomicFloat: Sendable {
    private let bits: Atomic<UInt32>
    init(_ value: Float = 0) { bits = Atomic(value.bitPattern) }
    var value: Float { get { Float(bitPattern: bits.load(ordering: .relaxed)) } set { bits.store(newValue.bitPattern, ordering: .relaxed) } }
    func updateMax(_ c: Float) {
        var cur = bits.load(ordering: .relaxed)
        while c > Float(bitPattern: cur) {
            let (ok, prev) = bits.weakCompareExchange(expected: cur, desired: c.bitPattern, ordering: .relaxed)
            if ok { return }; cur = prev
        }
    }
    func take() -> Float { Float(bitPattern: bits.exchange(Float(0).bitPattern, ordering: .relaxed)) }
}

final class AtomicFlag: Sendable {
    private let flag: Atomic<Bool>
    init(_ value: Bool = false) { flag = Atomic(value) }
    var value: Bool { get { flag.load(ordering: .relaxed) } set { flag.store(newValue, ordering: .relaxed) } }
}

final class AtomicDouble: Sendable {
    private let bits: Atomic<UInt64>
    init(_ value: Double = 0) { bits = Atomic(value.bitPattern) }
    var value: Double { Double(bitPattern: bits.load(ordering: .relaxed)) }
    func add(_ delta: Double) {
        var cur = bits.load(ordering: .relaxed)
        while true {
            let (ok, prev) = bits.weakCompareExchange(expected: cur, desired: (Double(bitPattern: cur) + delta).bitPattern, ordering: .relaxed)
            if ok { return }; cur = prev
        }
    }
}

// MARK: - Core Audio helpers & shared aggregate/tap engine

enum CA {
    static func address(_ sel: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
    static func get<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> T? {
        var a = address(sel), size = UInt32(MemoryLayout<T>.size)
        let p = UnsafeMutablePointer<T>.allocate(capacity: 1); defer { p.deallocate() }
        return AudioObjectGetPropertyData(obj, &a, 0, nil, &size, p) == noErr ? p.pointee : nil
    }
    static func string(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String? {
        var a = address(sel), size = UInt32(MemoryLayout<CFString?>.size), s: Unmanaged<CFString>?
        return AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &s) == noErr ? s?.takeRetainedValue() as String? : nil
    }
    static func objectList(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> [AudioObjectID] {
        var a = address(sel), size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(obj, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        return AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &ids) == noErr ? ids : []
    }
    static func devices() -> [AudioObjectID] { objectList(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices) }
    static func channels(_ dev: AudioObjectID, input: Bool) -> Int {
        var a = address(kAudioDevicePropertyStreamConfiguration, scope: input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput), size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(dev, &a, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment); defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(dev, &a, 0, nil, &size, raw) == noErr else { return 0 }
        return UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self)).reduce(0) { $0 + Int($1.mNumberChannels) }
    }
    static func ur44Device() -> AudioObjectID? { devices().first { isUR44Audio(string($0, kAudioObjectPropertyName) ?? "") } }
    static func isUR44Audio(_ name: String) -> Bool { name.range(of: #"\bUR44\b(?! (Stream|Chat) Mix)"#, options: .regularExpression) != nil }
    static func virtualOutputs() -> [StreamMix.OutputDevice] {
        devices().compactMap { dev in
            guard let t: UInt32 = get(dev, kAudioDevicePropertyTransportType), t == kAudioDeviceTransportTypeVirtual,
                  let uid = string(dev, kAudioDevicePropertyDeviceUID), let name = string(dev, kAudioObjectPropertyName),
                  channels(dev, input: false) >= 2 else { return nil }
            return StreamMix.OutputDevice(id: uid, name: name)
        }
    }
}

/// Shared lifecycle for a private Core Audio aggregate device with 0..N process taps, IOProc, lock-free peak/gains, and clean teardown.
final class CoreAudioTapEngine {
    struct TapSpec { let processes: [AudioObjectID]; let name: String; let muted: Bool; let onError: (OSStatus) -> String }

    private var taps: [AudioObjectID] = [], aggregate = AudioObjectID(kAudioObjectUnknown), ioProc: AudioDeviceIOProcID?
    private var scratch: UnsafeMutablePointer<Float32>?, gains: UnsafeMutableBufferPointer<Atomic<UInt32>>?
    let peak = AtomicFloat(0), meterEnabled = AtomicFlag(false)

    init(name: String, uidPrefix: String, mainSubDeviceUID: String, subDevices: [(uid: String, drift: Bool)],
         tapSpecs: [TapSpec], scratchCount: Int = 0, initialGains: [Float] = [],
         aggregateError: (OSStatus) -> String, startError: (OSStatus) -> String,
         render: @escaping (UnsafeMutableAudioBufferListPointer, UnsafeMutableAudioBufferListPointer, UnsafeMutablePointer<Float32>?, UnsafeMutableBufferPointer<Atomic<UInt32>>?, AtomicFloat, Bool) -> Void) throws {
        var tapList: [[String: Any]] = []
        for spec in tapSpecs where !spec.processes.isEmpty {
            let desc = CATapDescription(stereoMixdownOfProcesses: spec.processes)
            desc.name = spec.name; desc.isPrivate = true; desc.muteBehavior = spec.muted ? .mutedWhenTapped : .unmuted
            var tap = AudioObjectID(kAudioObjectUnknown)
            let st = AudioHardwareCreateProcessTap(desc, &tap)
            guard st == noErr else { stop(); throw AppRouter.RouteError(description: spec.onError(st)) }
            taps.append(tap); tapList.append([kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: desc.uuid.uuidString])
        }
        let dict: [String: Any] = [
            kAudioAggregateDeviceNameKey: name, kAudioAggregateDeviceUIDKey: uidPrefix + UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: mainSubDeviceUID, kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false, kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: subDevices.map { $0.drift ? [kAudioSubDeviceUIDKey: $0.uid, kAudioSubDeviceDriftCompensationKey: true] : [kAudioSubDeviceUIDKey: $0.uid] },
            kAudioAggregateDeviceTapListKey: tapList,
        ]
        var st = AudioHardwareCreateAggregateDevice(dict as CFDictionary, &aggregate)
        guard st == noErr else { stop(); throw AppRouter.RouteError(description: aggregateError(st)) }
        if scratchCount > 0 { let b = UnsafeMutablePointer<Float32>.allocate(capacity: scratchCount); b.initialize(repeating: 0, count: scratchCount); scratch = b }
        if !initialGains.isEmpty {
            let g = UnsafeMutableBufferPointer<Atomic<UInt32>>.allocate(capacity: initialGains.count)
            for (i, v) in initialGains.enumerated() { g.initializeElement(at: i, to: Atomic(v.bitPattern)) }
            gains = g
        }
        let sPtr = scratch, gPtr = gains, pk = peak, mFlag = meterEnabled
        st = AudioDeviceCreateIOProcIDWithBlock(&ioProc, aggregate, nil) { _, inData, _, outData, _ in
            let input = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
            let output = UnsafeMutableAudioBufferListPointer(outData)
            for b in output { if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) } }
            render(input, output, sPtr, gPtr, pk, mFlag.value)
        }
        guard st == noErr, let ioProc else { stop(); throw AppRouter.RouteError(description: startError(st)) }
        st = AudioDeviceStart(aggregate, ioProc)
        guard st == noErr else { stop(); throw AppRouter.RouteError(description: startError(st)) }
    }

    func setGain(at i: Int, _ gain: Float) { if let gains, i >= 0, i < gains.count { gains[i].store(gain.bitPattern, ordering: .relaxed) } }
    func setMeterEnabled(_ on: Bool) { meterEnabled.value = on; if !on { _ = peak.take() } }
    func takePeak() -> Float { peak.take() }

    func stop() {
        if aggregate != kAudioObjectUnknown {
            if let ioProc { AudioDeviceStop(aggregate, ioProc); AudioDeviceDestroyIOProcID(aggregate, ioProc) }
            AudioHardwareDestroyAggregateDevice(aggregate); aggregate = AudioObjectID(kAudioObjectUnknown)
        }
        ioProc = nil
        taps.forEach { AudioHardwareDestroyProcessTap($0) }; taps = []
        scratch?.deallocate(); scratch = nil
        if let gains { gains.deinitialize(); gains.deallocate(); self.gains = nil }
    }
    deinit { stop() }
}
