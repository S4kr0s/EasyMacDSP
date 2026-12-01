// incap <seconds>: RMS level per UR44 input channel, read straight from the device (needs microphone permission).
import CoreAudio
import Foundation
func str(_ o: AudioObjectID, _ s: AudioObjectPropertySelector) -> String { var a = AudioObjectPropertyAddress(mSelector: s, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0); var v: Unmanaged<CFString>?; var z = UInt32(8)
  return AudioObjectGetPropertyData(o, &a, 0, nil, &z, &v) == 0 ? v!.takeRetainedValue() as String : "" }
var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0); var z: UInt32 = 0
AudioObjectGetPropertyDataSize(1, &a, 0, nil, &z); var ids = [AudioObjectID](repeating: 0, count: Int(z) / 4); AudioObjectGetPropertyData(1, &a, 0, nil, &z, &ids)
guard let dev = ids.first(where: { str($0, kAudioObjectPropertyName).contains("UR44") }) else { print("no UR44"); exit(1) }
var sum = [Double](repeating: 0, count: 8); var n = 0.0
var proc: AudioDeviceIOProcID?
let st = AudioDeviceCreateIOProcIDWithBlock(&proc, dev, nil) { _, inData, _, _, _ in
  let bl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData)); var base = 0
  for b in bl { let ch = Int(b.mNumberChannels); guard let p = b.mData?.assumingMemoryBound(to: Float32.self), ch > 0 else { continue }
    let frames = Int(b.mDataByteSize) / 4 / ch
    for f in 0..<frames { for c in 0..<ch where base + c < 8 { let v = Double(p[f * ch + c]); sum[base + c] += v * v } }
    if base == 0 { n += Double(frames) }; base += ch }
}
guard st == 0, let proc else { print("ioproc failed", st); exit(1) }
AudioDeviceStart(dev, proc); Thread.sleep(forTimeInterval: Double(CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "2")!); AudioDeviceStop(dev, proc)
print((0..<6).map { sum[$0] > 0 ? String(format: "%.1f", 10 * log10(sum[$0] / max(1, n))) : "silent" }.joined(separator: "  "), " (dBFS RMS, inputs 1-6; frames \(Int(n)))")
