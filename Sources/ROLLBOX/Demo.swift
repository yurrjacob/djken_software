import Foundation
import AVFoundation

// Test beat: a built-in 124 BPM house loop played through the engine to the Mac's speakers,
// so pads, knobs and effects can be tried without rekordbox or a controller.
final class DemoPlayer {
    private let av = AVAudioEngine()
    private var node: AVAudioSourceNode?
    private(set) var engine: Engine?
    private var loop: [Float] = [], pos = 0
    private let inBuf = UnsafeMutablePointer<Float>.allocate(capacity: 8192)
    private let outL = UnsafeMutablePointer<Float>.allocate(capacity: 8192)
    private let outR = UnsafeMutablePointer<Float>.allocate(capacity: 8192)

    func start() throws -> Engine {
        let sr = av.outputNode.outputFormat(forBus: 0).sampleRate > 0 ? av.outputNode.outputFormat(forBus: 0).sampleRate : 48000
        let eng = Engine(sampleRate: sr); engine = eng
        loop = DemoPlayer.makeLoop(sr: sr); pos = 0
        let fmt = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2)!
        let n = AVAudioSourceNode(format: fmt) { [unowned self] _, _, count, abl in
            let frames = min(8192, Int(count)), bufs = UnsafeMutableAudioBufferListPointer(abl)
            for i in 0..<frames { self.inBuf[i] = self.loop[self.pos]; self.pos += 1; if self.pos == self.loop.count { self.pos = 0 } }
            eng.process(inL: self.inBuf, inR: self.inBuf, outL: self.outL, outR: self.outR, frames: frames)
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

    // 4 bars: kick on every beat, clap on 2 and 4, hats on the off-beats, a rolling bassline
    static func makeLoop(sr: Double) -> [Float] {
        let bpm = 124.0, beat = sr * 60 / bpm, n = Int(beat * 16)
        var x = [Float](repeating: 0, count: n)
        let kick = synthDrum(0, sr: Float(sr)), clap = synthDrum(2, sr: Float(sr)), hat = synthDrum(3, sr: Float(sr))
        func add(_ s: [Float], at b: Double, _ g: Float) { let o = Int(b * beat); for i in 0..<s.count where o + i < n { x[o + i] += s[i] * g } }
        for b in 0..<16 {
            add(kick, at: Double(b), 0.75)
            if b % 2 == 1 { add(clap, at: Double(b), 0.35) }
            add(hat, at: Double(b) + 0.5, 0.25)
        }
        let notes: [Double] = [55, 55, 65.41, 49, 55, 55, 73.42, 65.41]
        var lp: Float = 0, ph = 0.0
        for i in 0..<n {
            let b = Double(i) / beat, step = Int(b * 2) % 16, inStep = b * 2 - (b * 2).rounded(.down)
            let f = notes[step % notes.count] * (step % 2 == 1 ? 1 : 0)
            ph += f / sr; let saw = Float(2 * (ph - ph.rounded(.down)) - 1)
            let env = Float(f > 0 ? exp(-inStep * 3) : 0)
            lp += 0.08 * (saw * env - lp); x[i] += lp * 0.5
        }
        return x
    }
}
