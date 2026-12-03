import Foundation

// `ROLLBOX --selftest`: runs the engine on a made-up 124 BPM track, the same checks as the web version's tests.
enum SelfTest {
    static func track(_ secs: Double, _ a: Double, _ b: Double, changeAt: Double, sr: Double) -> ([Float], [Double]) {
        let n = Int(secs * sr); var x = [Float](repeating: 0, count: n), kicks: [Double] = []
        var t = 0.137
        while t < secs { kicks.append(t); t += 60 / (t < changeAt ? a : b) }
        for kt in kicks {
            let s0 = Int((kt * sr).rounded()); var ph = 0.0
            for i in 0..<Int(sr * 0.3) where s0 + i < n { let tt = Double(i) / sr; ph += 2 * .pi * (50 + 90 * exp(-tt * 30)) / sr; x[s0 + i] += Float(sin(ph) * exp(-tt * 8) * 0.6) }
            let h = Int(((kt + 30 / (kt < changeAt ? a : b)) * sr).rounded())
            for i in 0..<Int(sr * 0.05) where h + i < n { x[h + i] += Float.random(in: -1...1) * Float(exp(-Double(i) / sr * 60)) * 0.15 }
        }
        for i in 0..<n { x[i] += Float(sin(2 * .pi * 110 * Double(i) / sr) * 0.05) }
        return (x, kicks)
    }
    struct Result { var bpm: Double; var locked: Bool; var hits: [Double]; var peak: Float; var nan: Bool }
    static func render(_ secs: Double, _ a: Double, _ b: Double, changeAt: Double, events: [(Double, Event)]) -> (Result, [Double]) {
        let sr = 44100.0, e = Engine(sampleRate: sr), tempo = Tempo(engine: e)
        let (x, kicks) = track(secs, a, b, changeAt: changeAt, sr: sr)
        var hits: [Double] = []; e.onHit = { hits.append($0 / sr) }
        let blk = 512, oL = UnsafeMutablePointer<Float>.allocate(capacity: blk), oR = UnsafeMutablePointer<Float>.allocate(capacity: blk)
        var pos = 0, nextAnalysis = sr, evs = events.sorted { $0.0 < $1.0 }, peak: Float = 0, nan = false
        while pos + blk <= x.count {
            while let f = evs.first, f.0 * sr <= Double(pos) { e.post(f.1); evs.removeFirst() }
            x.withUnsafeBufferPointer { p in e.process(inL: p.baseAddress! + pos, inR: p.baseAddress! + pos, outL: oL, outR: oR, frames: blk) }
            for i in 0..<blk { if !oL[i].isFinite { nan = true }; peak = max(peak, abs(oL[i])) }
            pos += blk
            if Double(pos) >= nextAnalysis { tempo.analyze(); nextAnalysis += sr }
        }
        return (Result(bpm: e.bpm, locked: e.locked, hits: hits, peak: peak, nan: nan), kicks)
    }
    static func run() -> Bool {
        var ok = true
        func expect(_ c: Bool, _ msg: String) { print((c ? "PASS " : "FAIL ") + msg); if !c { ok = false } }
        let r4 = FX.r4.rawValue
        let (a, kicks) = render(20, 124, 124, changeAt: 99, events: [(12.0, Event(kind: .drum, id: 0)), (12.003, Event(kind: .padOn, id: r4)), (16, Event(kind: .padOff, id: r4))])
        expect(abs(a.bpm - 124) < 0.2 && a.locked, "steady 124 BPM locks (got \(a.bpm))")
        let errs = a.hits.map { h in kicks.map { abs($0 - h) }.min()! * 1000 }
        expect(a.hits.count >= 7 && errs.dropFirst().allSatisfy { $0 < 10 }, "roll 1/4 hits land on the kicks (\(errs.map { Int($0) }) ms)")
        let (b, _) = render(25, 124, 128, changeAt: 10, events: [])
        expect(abs(b.bpm - 128) < 0.2 && b.locked, "follows a tempo change to 128 (got \(b.bpm))")
        let all: [FX] = [.hpfecho, .lpfecho, .crushecho, .noise, .trem, .riser, .pitch, .r8, .delay, .spiral, .dub, .reverb, .shimmer, .horn, .siren, .laser, .rewind, .buildup, .stut8, .bpfecho, .spiralDown, .reverbUp, .reverbDown]
        var evs = all.map { (4.0, Event(kind: .padOn, id: $0.rawValue)) }
        evs += [0, 3, 4, 5].map { (4.0, Event(kind: .knob, id: $0, a: 1)) }; evs.append((4.0, Event(kind: .knob, id: 6, a: 0.9)))
        let (c, _) = render(14, 126, 126, changeAt: 99, events: evs)
        expect(!c.nan && c.peak <= 1, "every effect at once stays clean (peak \(c.peak))")
        let (d, _) = render(10, 124, 124, changeAt: 99, events: [(4, Event(kind: .padOn, id: FX.brake.rawValue)), (6, Event(kind: .padOff, id: FX.brake.rawValue)),
                                                                 (7, Event(kind: .padOn, id: FX.rewind.rawValue)), (9, Event(kind: .padOff, id: FX.rewind.rawValue))])
        expect(!d.nan && d.peak <= 1, "brake and rewind stay clean (peak \(d.peak))")
        let (e, _) = render(10, 124, 124, changeAt: 99, events: [(4, Event(kind: .padOn, id: FX.echoout.rawValue)), (7, Event(kind: .padOff, id: FX.echoout.rawValue))])
        expect(!e.nan && e.peak <= 1, "echo out stays clean (peak \(e.peak))")
        let r8 = FX.r8.rawValue
        let (f, kf) = render(20, 124, 124, changeAt: 99, events: [(12.0, Event(kind: .padOn, id: r4)), (13.5, Event(kind: .padOn, id: r8)), (15, Event(kind: .padOff, id: r8)), (16, Event(kind: .padOff, id: r4))])
        let beat = 60.0 / 124, offs = f.hits.map { h -> Double in let k = kf.min { abs($0 - h) < abs($1 - h) }!; return abs(h - k).truncatingRemainder(dividingBy: beat / 2) }
        let gaps = zip(f.hits.dropFirst(), f.hits).map { $0 - $1 }
        expect(offs.allSatisfy { $0 < 0.01 || beat / 2 - $0 < 0.01 } && gaps.allSatisfy { $0 > beat / 2 - 0.01 }, "switching 1/4 to 1/8 stays on the grid with no doubled hits")
        // hold 1/2, add 1/4, add 1/8, then let go of 1/2 and 1/4: the 1/8 roll must keep going with no gap
        let r2 = FX.r2.rawValue
        let (g, _) = render(20, 124, 124, changeAt: 99, events: [(11.0, Event(kind: .padOn, id: r2)), (12.0, Event(kind: .padOn, id: r4)), (13.0, Event(kind: .padOn, id: r8)),
                                                                 (14.0, Event(kind: .padOff, id: r2)), (14.6, Event(kind: .padOff, id: r4)), (16.0, Event(kind: .padOff, id: r8))])
        let later = g.hits.filter { $0 > 13.3 && $0 < 15.9 }, gapsG = zip(later.dropFirst(), later).map { $0 - $1 }
        expect(gapsG.allSatisfy { abs($0 - beat / 2) < 0.01 }, "letting go of the pads underneath keeps the 1/8 roll steady (gaps \(gapsG.map { Int($0 * 1000) }) ms)")
        // a tempo correction mid-roll (grid off by 0.1 beat) must glide, not jump: every 1/8 gap within 6%
        let (h, _) = render(20, 124, 124, changeAt: 99, events: [(10.0, Event(kind: .padOn, id: r8)), (14.0, Event(kind: .grid, a: 14.0 * 44100 + 0.1 * 44100 * 60 / 124, b: 124)), (18, Event(kind: .padOff, id: r8))])
        let gh = zip(h.hits.dropFirst(), h.hits).map { $0 - $1 }.filter { _ in true }
        expect(gh.allSatisfy { abs($0 / (beat / 2) - 1) < 0.06 }, "a tempo correction mid-roll glides with no stutter (gaps \(Int(gh.min()! * 1000))-\(Int(gh.max()! * 1000)) ms)")
        // fast rolls pressed just after a beat: no two hits closer than half a step
        for (fx, d) in [(FX.r16, 0.25), (FX.r32, 0.125)] {
            var worst = 9.0
            for late in stride(from: 0.0, through: 0.2, by: 0.02) {
                let t = 0.137 + (24 + late) * beat
                let (q, _) = render(16, 124, 124, changeAt: 99, events: [(t, Event(kind: .padOn, id: fx.rawValue)), (t + 1.5, Event(kind: .padOff, id: fx.rawValue))])
                worst = min(worst, zip(q.hits.dropFirst(), q.hits).map { $0 - $1 }.min() ?? 9)
            }
            expect(worst > 0.45 * d * beat, "\(fx.name) never double-hits when pressed just after a beat (closest gap \(Int(worst * 1000)) ms)")
        }
        // every echo and reverb must die away: on for 1 second at full feedback and space, then 12 seconds later it must be silent
        for fx: FX in [.hpfecho, .lpfecho, .crushecho, .bpfecho, .delay, .spiral, .spiralDown, .dub, .reverb, .reverbUp, .reverbDown, .shimmer, .echoout] {
            let e = Engine(sampleRate: 44100), oL = UnsafeMutablePointer<Float>.allocate(capacity: 512), oR = UnsafeMutablePointer<Float>.allocate(capacity: 512)
            let (x, _) = track(2, 124, 124, changeAt: 99, sr: 44100)
            e.post(Event(kind: .knob, id: 3, a: 1)); e.post(Event(kind: .knob, id: 5, a: 1)); e.post(Event(kind: .knob, id: 4, a: 1))
            e.post(Event(kind: .padOn, id: fx.rawValue))
            var tail: Float = 0
            let names = ["hpf", "lpf", "crush", "bpf", "delay", "spiral", "spiralDn", "dub", "outEcho", "rev", "shim", "revUp", "revDn", "dry", "voices"]
            var partMax = [Float](repeating: 0, count: names.count)
            for blk in 0..<(15 * 44100 / 512) {
                if blk == 44100 / 512 { e.post(Event(kind: .padOff, id: fx.rawValue)) }
                let pos = blk * 512
                if pos + 512 <= x.count { x.withUnsafeBufferPointer { p in e.process(inL: p.baseAddress! + pos, inR: p.baseAddress! + pos, outL: oL, outR: oR, frames: 512) } }
                else { e.process(inL: nil, inR: nil, outL: oL, outR: oR, frames: 512) }
                if blk > 14 * 44100 / 512 {
                    for i in 0..<512 { tail = max(tail, abs(oL[i])) }
                    let v: [Float] = [e.hpf.ol, e.lpf.ol, e.crush.ol, e.bpf.ol, e.delay.ol, e.spiral.ol, e.spiralDn.ol, e.dub.ol, e.outEcho.ol, e.rev.ol, e.shim.ol, e.revUp.ol, e.revDn.ol, e.dryG, Float(e.voices.filter { $0.live }.count)]
                    for k in 0..<v.count { partMax[k] = max(partMax[k], abs(v[k])) }
                }
            }
            let loud = zip(names, partMax).filter { $0.1 > 0.0002 }.map { "\($0.0)=\($0.1)" }.joined(separator: " ")
            expect(tail < 0.001, "\(fx.name) fades away after you let go (level after 13 s: \(tail)) \(loud)")
        }
        // nothing may make sound by itself: every effect off, Space and Feedback at max, silence in, for 10 seconds
        do {
            let e = Engine(sampleRate: 44100), oL = UnsafeMutablePointer<Float>.allocate(capacity: 512), oR = UnsafeMutablePointer<Float>.allocate(capacity: 512)
            for k in [3, 4, 5] { e.post(Event(kind: .knob, id: k, a: 1)) }
            var peak: Float = 0
            for _ in 0..<(10 * 44100 / 512) { e.process(inL: nil, inR: nil, outL: oL, outR: oR, frames: 512); for i in 0..<512 { peak = max(peak, abs(oL[i])) } }
            expect(peak == 0, "silence in, nothing switched on: total silence out at max Space (peak \(peak))")
        }
        // metronome: one click per beat into the headphone buffer, nothing added to the main output
        do {
            let e = Engine(sampleRate: 44100), oL = UnsafeMutablePointer<Float>.allocate(capacity: 512), oR = UnsafeMutablePointer<Float>.allocate(capacity: 512), ck = UnsafeMutablePointer<Float>.allocate(capacity: 512)
            e.post(Event(kind: .metro, a: 1, b: 0.5))
            var clicks = 0, quiet = 99999, mainPeak: Float = 0 // a click = sound after at least 50 ms of quiet
            for _ in 0..<(6 * 44100 / 512) {
                e.process(inL: nil, inR: nil, outL: oL, outR: oR, frames: 512, clickOut: ck)
                for i in 0..<512 {
                    if abs(ck[i]) > 0.02 { if quiet > 2205 { clicks += 1 }; quiet = 0 } else { quiet += 1 }
                    mainPeak = max(mainPeak, abs(oL[i]))
                }
            }
            expect((11...13).contains(clicks) && mainPeak == 0, "metronome clicks once per beat in the headphones only (\(clicks) clicks in 6 s at 120 BPM)")
        }
        // ---- RMX sections ----
        func run(_ e: Engine, _ secs: Double, input: (Int) -> Float = { _ in 0 }) -> (peak: Float, lowRMS: Float) {
            let oL = UnsafeMutablePointer<Float>.allocate(capacity: 512), oR = UnsafeMutablePointer<Float>.allocate(capacity: 512), inB = UnsafeMutablePointer<Float>.allocate(capacity: 512)
            var peak: Float = 0, acc: Float = 0, cnt = 0
            for blk in 0..<Int(secs * 44100 / 512) {
                for i in 0..<512 { inB[i] = input(blk * 512 + i) }
                e.process(inL: inB, inR: inB, outL: oL, outR: oR, frames: 512)
                for i in 0..<512 { peak = max(peak, abs(oL[i])); if blk > Int(secs * 44100 / 512) / 2 { acc += oL[i] * oL[i]; cnt += 1 } }
            }
            return (peak, (acc / Float(max(cnt, 1))).squareRoot())
        }
        let bass: (Int) -> Float = { Float(sin(2 * Double.pi * 60 * Double($0) / 44100)) * 0.5 }
        do { // Isolator: LOW all the way left kills the bass
            let e = Engine(sampleRate: 44100); e.post(Event(kind: .isoOn, a: 1)); e.post(Event(kind: .isoMode, id: 0)); e.post(Event(kind: .isoKnob, id: 0, a: -1))
            let dry = run(Engine(sampleRate: 44100), 2, input: bass).lowRMS, cut = run(e, 2, input: bass).lowRMS
            expect(cut < dry * 0.1, "Isolate: LOW fully left kills the bass (\(Int(cut / dry * 100))% left)")
        }
        do { // Isolate DRIVE stays clean (no NaN, no clipping past the limiter)
            let e = Engine(sampleRate: 44100); e.post(Event(kind: .isoOn, a: 1)); e.post(Event(kind: .isoMode, id: 3)); for b in 0..<3 { e.post(Event(kind: .isoKnob, id: b, a: 1)) }
            let r = run(e, 2, input: bass); expect(r.peak <= 1 && r.peak.isFinite, "Isolate: DRIVE on every band stays clean (peak \(r.peak))")
        }
        for mode in 1...3 { // every Isolate mode, both directions, stays clean
            for dir in [-1.0, 1.0] {
                let e = Engine(sampleRate: 44100); e.post(Event(kind: .isoOn, a: 1)); e.post(Event(kind: .isoMode, id: mode)); for b in 0..<3 { e.post(Event(kind: .isoKnob, id: b, a: dir)) }
                let r = run(e, 2, input: bass); expect(r.peak <= 1 && r.peak.isFinite, "Isolate mode \(mode) \(dir < 0 ? "left" : "right") stays clean")
            }
        }
        do { // FX SOURCE: input off means the echo gets nothing, but the song still plays
            let e = Engine(sampleRate: 44100); e.post(Event(kind: .fxSrc, a: 0, b: 0)); e.post(Event(kind: .padOn, id: FX.hpfecho.rawValue))
            _ = run(e, 1, input: bass); expect(e.hpf.ol == 0 && e.hpf.or == 0, "FX SOURCE input off: HPF Echo hears nothing")
        }
        expect(after([(.r4, true)]).rolling, "roll starts")
        do { // HOLD keeps the roll going after the pad is let go
            let e = Engine(sampleRate: 44100); e.post(Event(kind: .xHold, a: 1)); e.post(Event(kind: .padOn, id: FX.r4.rawValue)); _ = run(e, 0.5)
            e.post(Event(kind: .padOff, id: FX.r4.rawValue)); _ = run(e, 0.5); expect(e.rolling, "HOLD keeps rolling after the pad is let go")
            e.post(Event(kind: .xHold, a: 0)); _ = run(e, 0.1); expect(!e.rolling, "HOLD off stops the held roll")
        }
        do { // DIVIDE ROLL: twice as fast after a bar
            let e = Engine(sampleRate: 44100); e.post(Event(kind: .divide, a: 1)); e.post(Event(kind: .padOn, id: FX.r4.rawValue)); _ = run(e, 3)
            expect(e.rollDiv <= 0.5, "DIVIDE ROLL speeds up after a bar (now 1/\(Int(1 / e.rollDiv * 4)))")
        }
        do { // MUTE: roll running, nothing heard
            let e = Engine(sampleRate: 44100); e.post(Event(kind: .xMute, a: 1)); e.post(Event(kind: .padOn, id: FX.r8.rawValue))
            expect(run(e, 2).peak == 0, "MUTE silences the X-PAD")
        }
        do { // BANK B plays its own kit
            let e = Engine(sampleRate: 44100); e.post(Event(kind: .bank, a: 1)); _ = run(e, 0.05); expect(e.kitBuf(0) == 10 && e.drums[10].count > 1000, "BANK B uses the second kit")
        }
        do { // OVERDUB records a tap into the loop and plays it back next bar; DELETE clears it
            let e = Engine(sampleRate: 44100); e.post(Event(kind: .overdub, a: 1)); _ = run(e, 0.3)
            e.post(Event(kind: .tapDrum, id: 0)); _ = run(e, 0.1)
            expect(e.pattern.contains { $0 != 0 }, "OVERDUB stores the tapped drum in the loop")
            let later = run(e, 2.5).peak; expect(later > 0.1, "OVERDUB plays it back on the next bar")
            e.post(Event(kind: .odClear)); _ = run(e, 0.05); expect(!e.pattern.contains { $0 != 0 }, "DELETE clears the loop")
        }
        do { // RELEASE lever half way: the brake slows to half speed, not a full stop
            let e = Engine(sampleRate: 44100); e.post(Event(kind: .relAmt, a: 0.5)); e.post(Event(kind: .padOn, id: FX.brake.rawValue))
            _ = run(e, 2, input: bass); expect(abs(e.tapeRate - 0.5) < 0.05, "RELEASE lever half way: Vinyl Brake slows to half speed (\(e.tapeRate))")
        }
        // press/release order checks: run events through a live engine and look at its state
        func after(_ evs: [(FX, Bool)]) -> Engine {
            let e = Engine(sampleRate: 44100), oL = UnsafeMutablePointer<Float>.allocate(capacity: 512), oR = UnsafeMutablePointer<Float>.allocate(capacity: 512)
            for _ in 0..<20 { e.process(inL: nil, inR: nil, outL: oL, outR: oR, frames: 512) }
            for (f, on) in evs { e.post(Event(kind: on ? .padOn : .padOff, id: f.rawValue)); for _ in 0..<8 { e.process(inL: nil, inR: nil, outL: oL, outR: oR, frames: 512) } }
            return e
        }
        expect(after([(.hpfecho, true), (.hpfecho, true), (.hpfecho, false)]).hpf.on, "same effect on two pads: letting go of one keeps it on")
        expect(!after([(.hpfecho, true), (.hpfecho, true), (.hpfecho, false), (.hpfecho, false)]).hpf.on, "same effect on two pads: letting go of both turns it off")
        expect(after([(.brake, true), (.rewind, true), (.rewind, false)]).brakeOn, "brake still held after letting go of rewind keeps braking")
        let st = after([(.stut4, true), (.stut8, true), (.stut8, false)])
        expect(st.stutOn && abs(st.stutLen - 0.25 * st.spb) < 1, "stutter 1/4 still held after letting go of 1/8 keeps stuttering at 1/4")
        expect(after([(.riser, true), (.buildup, true), (.buildup, false)]).riserOn, "white noise still held after the build-up ends keeps rising")
        expect(after([(.buildup, true), (.riser, true), (.riser, false)]).riserOn, "build-up keeps its noise when white noise is let go")
        let bu = after([(.buildup, true), (.r4, true), (.r4, false)])
        expect(bu.rolling && bu.buildOn, "letting go of a roll pad during a build-up keeps the build-up rolling")
        let br = after([(.r8, true), (.buildup, true), (.buildup, false)])
        expect(br.rolling && br.rollDiv == 0.5, "after the build-up, the held 1/8 pad rolls at 1/8 again")
        expect(!after([(.r4, true), (.r8, true), (.r4, false), (.r8, false)]).rolling, "letting go of every roll pad stops the roll")
        // switching rolls while a hit is sounding must not cut it off (that cut was the hiccup)
        for seq in [[(FX.r4, true), (.r16, true)], [(FX.r8, true), (.r32, true)], [(FX.r4, true), (.r16, true), (.r16, false)]] {
            let e = after(seq)
            expect(!e.voices.contains { $0.live && $0.fading }, "switching \(seq.map { $0.0.name }.joined(separator: " then ")) lets the sounding hit ring out")
        }
        // Link: two clocks on one Mac must find each other and share tempo and beat (like rekordbox and ROLLBOX)
        let la = LinkClock(), lb = LinkClock(); la.enable(true); lb.enable(true)
        var waited = 0.0
        while (la.peers == 0 || lb.peers == 0) && waited < 8 { Thread.sleep(forTimeInterval: 0.25); waited += 0.25 }
        la.setTempo(131.5); Thread.sleep(forTimeInterval: 1.5)
        let ba = la.now(ahead: 0), bb = lb.now(ahead: 0)
        expect(la.peers > 0 && abs(bb.bpm - 131.5) < 0.01 && abs(ba.beat - bb.beat) < 0.02,
               "Link: two apps on one Mac share tempo and beat (peers \(la.peers), bpm \(bb.bpm), beat gap \(abs(ba.beat - bb.beat)))")
        // Link-locked roll, fed the real time each block, keeps exact spacing
        let eL = Engine(sampleRate: 44100); eL.linkClock = lb; eL.post(Event(kind: .link, a: 1))
        var lh: [Double] = []; eL.onHit = { lh.append($0 / 44100) }
        let oL2 = UnsafeMutablePointer<Float>.allocate(capacity: 512), oR2 = UnsafeMutablePointer<Float>.allocate(capacity: 512)
        let t0 = LinkClock.micros(hostTime: mach_absolute_time())
        for blk in 0..<1200 {
            if blk == 50 { eL.post(Event(kind: .padOn, id: FX.r8.rawValue)) }
            eL.process(inL: nil, inR: nil, outL: oL2, outR: oR2, frames: 512, hostMicros: t0 + Int64(Double(blk * 512) / 44100 * 1e6))
        }
        let lg = zip(lh.dropFirst(2), lh.dropFirst()).map { $0 - $1 }, lbeat = 60 / bb.bpm
        expect(lg.count > 20 && lg.allSatisfy { abs($0 / (lbeat / 2) - 1) < 0.01 }, "Link-locked 1/8 roll is evenly spaced (\(lg.count) gaps)")
        for st in BeatStyle.allCases { // song BPM detection for practice tracks
            let one = DemoPlayer.makeLoop(st, sr: 44100); var song: [Float] = []; while song.count < 44100 * 40 { song += one }
            let got = detectBPM(song, sr: 44100) ?? 0
            expect(abs(got - st.bpm) < 0.6, "detects a \(Int(st.bpm)) BPM song (got \(got))")
        }
        la.enable(false); lb.enable(false)
        return ok
    }
}
