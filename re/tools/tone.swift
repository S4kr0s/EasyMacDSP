// tone: play sine segments on chosen output channels of the default output device.
// usage: tone <freqHz> <seg> [<seg>...]   seg = <channel 1-based>:<dBFS peak>:<seconds>   (channel 0 = silence)
// Prints "<epoch_ms> <seg>" when each segment starts.
import AVFoundation
let args = CommandLine.arguments
let freq = Double(args[1])!
struct Seg { let ch: Int; let amp: Float; let dur: Double; let label: String }
let segs = args.dropFirst(2).map { s -> Seg in let p = s.split(separator: ":"); return Seg(ch: Int(p[0])!, amp: Float(pow(10.0, Double(p[1])! / 20.0)), dur: Double(p[2])!, label: s) }
let engine = AVAudioEngine()
let out = engine.outputNode
let hw = out.outputFormat(forBus: 0)
let n = Int(hw.channelCount), sr = hw.sampleRate
FileHandle.standardError.write("device channels=\(n) rate=\(sr)\n".data(using: .utf8)!)
guard n >= 4 else { print("need >=4 channels"); exit(1) }
let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(n))!
let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sr, interleaved: false, channelLayout: layout)
var bounds: [(Double, Seg)] = []; var t = 0.0
for s in segs { bounds.append((t, s)); t += s.dur }
let total = t
var frame: Int64 = 0; var phase = 0.0
let src = AVAudioSourceNode(format: fmt) { _, _, count, abl -> OSStatus in
  let bufs = UnsafeMutableAudioBufferListPointer(abl)
  for b in bufs { memset(b.mData, 0, Int(b.mDataByteSize)) }
  for i in 0..<Int(count) {
    let now = Double(frame + Int64(i)) / sr
    guard let (start, s) = bounds.last(where: { $0.0 <= now }), now < total, s.ch > 0, s.ch <= bufs.count else { continue }
    let into = now - start, left = s.dur - into
    let env = Float(min(1.0, min(into, left) / 0.02))            // 20 ms fades
    phase += 2 * Double.pi * freq / sr; if phase > 2 * Double.pi { phase -= 2 * Double.pi }
    bufs[s.ch - 1].mData!.assumingMemoryBound(to: Float.self)[i] = s.amp * env * Float(sin(phase))
  }
  frame += Int64(count); return noErr
}
engine.attach(src); engine.connect(src, to: out, format: fmt)
try engine.start()
let t0 = Date()
for (start, s) in bounds { let d = start - Date().timeIntervalSince(t0); if d > 0 { Thread.sleep(forTimeInterval: d) }
  print(Int64(Date().timeIntervalSince1970 * 1000), s.label); fflush(stdout) }
Thread.sleep(forTimeInterval: max(0, total - Date().timeIntervalSince(t0)) + 0.2)
engine.stop()
