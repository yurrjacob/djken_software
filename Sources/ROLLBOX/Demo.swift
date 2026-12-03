import Foundation
import AVFoundation

// Test beat: a built-in 124 BPM house loop played through the engine to the Mac's speakers,
// so pads, knobs and effects can be tried without rekordbox or a controller.
final class DemoPlayer {
    private let av = AVAudioEngine()
    private var node: AVAudioSourceNode?
    private(set) var engine: Engine?
    private var loop: [Float] = [], pos = 0.0
    // for the waveform: loudest sample in every 256, where we are, and the loop's sample rate
    static let peakHop = 256
    private(set) var peaks: [Float] = [], bands: [[Float]] = [[], [], []], loopRate = 48000.0 // bands: low, mid, high (for 3-band colors)
    var position: Double { pos } // ponytail: read without a lock; a slightly stale value only nudges the drawing
    var rate = 1.0 // playback speed, like a pitch fader (written by the UI, read by the audio thread)
    private let inBuf = UnsafeMutablePointer<Float>.allocate(capacity: 8192)
    private let outL = UnsafeMutablePointer<Float>.allocate(capacity: 8192)
    private let outR = UnsafeMutablePointer<Float>.allocate(capacity: 8192)

    // style nil: no beat, just the pads (silence goes in)
    var outputRate: Double { let r = av.outputNode.outputFormat(forBus: 0).sampleRate; return r > 0 ? r : 48000 }
    func start(loop custom: [Float]) throws -> Engine { pendingLoop = custom; defer { pendingLoop = nil }; return try start(nil) }
    private var pendingLoop: [Float]?
    func start(_ style: BeatStyle?) throws -> Engine {
        let sr = av.outputNode.outputFormat(forBus: 0).sampleRate > 0 ? av.outputNode.outputFormat(forBus: 0).sampleRate : 48000
        let eng = Engine(sampleRate: sr); engine = eng
        loop = pendingLoop ?? style.map { DemoPlayer.makeLoop($0, sr: sr) } ?? [Float](repeating: 0, count: 1024); pos = 0
        loopRate = sr
        let h = DemoPlayer.peakHop
        let np = (loop.count + h - 1) / h, kl = Float(1 - exp(-2 * Double.pi * 200 / sr)), kh = Float(1 - exp(-2 * Double.pi * 2500 / sr))
        var pk = [Float](repeating: 0, count: np), b = [[Float]](repeating: [Float](repeating: 0, count: np), count: 3), lo: Float = 0, lp: Float = 0
        for (j, v) in loop.enumerated() {
            lo += kl * (v - lo); lp += kh * (v - lp)
            let i = j / h; pk[i] = max(pk[i], abs(v)); b[0][i] = max(b[0][i], abs(lo)); b[1][i] = max(b[1][i], abs(lp - lo)); b[2][i] = max(b[2][i], abs(v - lp))
        }
        let top = max(pk.max() ?? 1, 1e-6)
        peaks = pk.map { $0 / top }; bands = b.map { $0.map { min(1, $0 / top) } }
        let fmt = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2)!
        let n = AVAudioSourceNode(format: fmt) { [unowned self] _, ts, count, abl in
            let frames = min(8192, Int(count)), bufs = UnsafeMutableAudioBufferListPointer(abl)
            let L = self.loop.count, rt = self.rate
            for i in 0..<frames {
                let p = Int(self.pos), f = Float(self.pos - Double(p)), q = p + 1 == L ? 0 : p + 1
                self.inBuf[i] = self.loop[p] + (self.loop[q] - self.loop[p]) * f
                self.pos += rt; if self.pos >= Double(L) { self.pos -= Double(L) }
            }
            let host = ts.pointee.mFlags.contains(.hostTimeValid) ? LinkClock.micros(hostTime: ts.pointee.mHostTime) : nil
            eng.process(inL: self.inBuf, inR: self.inBuf, outL: self.outL, outR: self.outR, frames: frames, hostMicros: host)
            if bufs.count >= 2, let l = bufs[0].mData?.assumingMemoryBound(to: Float.self), let r = bufs[1].mData?.assumingMemoryBound(to: Float.self) {
                for i in 0..<frames { l[i] = self.outL[i]; r[i] = self.outR[i] }
            }
            return noErr
        }
        node = n; av.attach(n); av.connect(n, to: av.mainMixerNode, format: fmt)
        try av.start()
        return eng
    }
    func stop() { av.stop(); if let n = node { av.detach(n) }; node = nil; engine = nil }

    // built-in loops, 4 bars each, all made from the engine's own synth drums
    static func makeLoop(_ style: BeatStyle, sr: Double) -> [Float] {
        let beat = sr * 60 / style.bpm, n = Int(beat * 16)
        var x = [Float](repeating: 0, count: n)
        let kick = synthDrum(0, sr: Float(sr)), snare = synthDrum(1, sr: Float(sr)), clap = synthDrum(2, sr: Float(sr)), hat = synthDrum(3, sr: Float(sr))
        func add(_ s: [Float], _ b: Double, _ g: Float) { let o = Int(b * beat); for i in 0..<s.count where o + i < n { x[o + i] += s[i] * g } }
        // bass: one note per 16th step (0 = rest), as a filtered saw with a short pluck
        func bass(_ steps: [Double], _ decay: Double, _ bright: Float) {
            var lp: Float = 0, ph = 0.0
            for i in 0..<n {
                let b = Double(i) / beat, st = Int(b * 4) % steps.count, inStep = b * 4 - (b * 4).rounded(.down), f = steps[st]
                ph += f / sr; let saw = Float(2 * (ph - ph.rounded(.down)) - 1)
                lp += bright * (saw * Float(f > 0 ? exp(-inStep * decay) : 0) - lp); x[i] += lp * 0.55
            }
        }
        let A = 55.0, C = 65.41, D = 73.42, G = 49.0, E = 41.2, F = 43.65
        switch style {
        case .house:
            for b in 0..<16 { add(kick, Double(b), 0.75); if b % 2 == 1 { add(clap, Double(b), 0.35) }; add(hat, Double(b) + 0.5, 0.25) }
            bass([0, 0, A, 0, 0, 0, A, 0, 0, 0, C, 0, 0, 0, G, 0], 3, 0.08)
        case .techHouse:
            for b in 0..<16 { add(kick, Double(b), 0.8); if b % 2 == 1 { add(clap, Double(b), 0.3) }; add(hat, Double(b) + 0.5, 0.3) }
            for s16 in 0..<64 where s16 % 4 != 2 { add(hat, Double(s16) / 4, 0.08) }
            bass([0, A, A, 0, 0, A, 0, A, 0, A, A, 0, 0, C, 0, A], 6, 0.12)
        case .hipHop:
            for bar in 0..<4 {
                let o = Double(bar * 4)
                for k in [0, 1.75, 2.5] { add(kick, o + k, 0.8) }
                add(snare, o + 1, 0.55); add(snare, o + 3, 0.55)
                for h in 0..<8 { add(hat, o + Double(h) / 2 + (h % 2 == 1 ? 0.08 : 0), h % 2 == 0 ? 0.22 : 0.12) } // a little swing
            }
            bass([E, E, E, E, E, E, E, 0, 0, 0, G, G, G, 0, 0, 0], 0.6, 0.05)
        case .edm:
            for b in 0..<16 { add(kick, Double(b), 0.85); if b % 2 == 1 { add(clap, Double(b), 0.45) }; add(hat, Double(b) + 0.5, 0.3) }
            bass([0, 0, F, 0, 0, 0, F, 0, 0, 0, D, 0, 0, 0, C, 0].map { $0 * 2 }, 4, 0.2)
        }
        let pk = x.map { abs($0) }.max() ?? 1
        return x.map { $0 * 0.8 / pk }
    }
}

enum BeatStyle: String, CaseIterable {
    case house = "House", techHouse = "Tech House", hipHop = "Hip-Hop", edm = "EDM"
    var bpm: Double { switch self { case .house: return 124; case .techHouse: return 126; case .hipHop: return 92; case .edm: return 128 } }
}
