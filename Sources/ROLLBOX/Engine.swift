import Foundation
import os

// The effects engine. Runs on the audio thread: no allocation, no locks that wait.
// Ported from the tested web version; same maths, same numbers.

let TAU = Float.pi * 2
@inline(__always) func clampf(_ x: Float, _ a: Float, _ b: Float) -> Float { x < a ? a : (x > b ? b : x) }
@inline(__always) func clampd(_ x: Double, _ a: Double, _ b: Double) -> Double { x < a ? a : (x > b ? b : x) }

struct Biquad {
    enum Kind { case lp, hp, bp }
    var b0: Float = 1, b1: Float = 0, b2: Float = 0, a1: Float = 0, a2: Float = 0
    var s1: Float = 0, s2: Float = 0, t1: Float = 0, t2: Float = 0
    mutating func set(_ k: Kind, _ freq: Float, _ q: Float, _ sr: Float) {
        let f = clampf(freq, 10, sr * 0.45)
        let w = TAU * f / sr, c = cos(w), s = sin(w), a = s / (2 * q), a0 = 1 + a
        var x0: Float, x1: Float, x2: Float
        switch k {
        case .lp: x0 = (1 - c) / 2; x1 = 1 - c; x2 = x0
        case .hp: x0 = (1 + c) / 2; x1 = -(1 + c); x2 = x0
        case .bp: x0 = a; x1 = 0; x2 = -a
        }
        b0 = x0 / a0; b1 = x1 / a0; b2 = x2 / a0; a1 = -2 * c / a0; a2 = (1 - a) / a0
    }
    @inline(__always) mutating func L(_ x: Float) -> Float { let y = b0 * x + s1; s1 = b1 * x - a1 * y + s2; s2 = b2 * x - a2 * y; return y }
    @inline(__always) mutating func R(_ x: Float) -> Float { let y = b0 * x + t1; t1 = b1 * x - a1 * y + t2; t2 = b2 * x - a2 * y; return y }
}

final class DelayLine {
    let n: Int; let l: UnsafeMutablePointer<Float>; let r: UnsafeMutablePointer<Float>
    var w = 0, ol: Float = 0, or: Float = 0
    init(_ samples: Int) {
        n = samples + 4
        l = .allocate(capacity: n); l.initialize(repeating: 0, count: n)
        r = .allocate(capacity: n); r.initialize(repeating: 0, count: n)
    }
    @inline(__always) func tap(_ d: Float) {
        var p = Float(w) - d; if p < 0 { p += Float(n) }
        let i = Int(p), f = p - Float(i), j = i + 1 == n ? 0 : i + 1
        ol = l[i] + (l[j] - l[i]) * f; or = r[i] + (r[j] - r[i]) * f
    }
    @inline(__always) func push(_ a: Float, _ b: Float) { l[w] = a; r[w] = b; w += 1; if w == n { w = 0 } }
}

// one engine for every echo-type effect; kind decides the colour of the repeats
final class Echo {
    enum Kind { case hpf, lpf, crush, clean, spiral, dub, bpf }
    let kind: Kind; let dl: DelayLine
    var on = false, send: Float = 0, d: Float, a: Float = 0, b: Float = 0, c: Float = 0, e: Float = 0
    var cnt = 0, hl: Float = 0, hr: Float = 0, ol: Float = 0, or: Float = 0
    let k140: Float, k250: Float, k900: Float, k1300: Float, k1400: Float
    init(_ kind: Kind, sr: Float) {
        self.kind = kind; dl = DelayLine(Int(4.5 * sr)); d = sr * 0.25
        let op = { (fc: Float) in 1 - exp(-TAU * fc / sr) }
        k140 = op(140); k250 = op(250); k900 = op(900); k1300 = op(1300); k1400 = op(1400)
    }
    @inline(__always) func step(_ il: Float, _ ir: Float, _ dTarget: Float, _ fb: Float) {
        send += ((on ? 1 : 0) - send) * 0.003
        d += (dTarget - d) * (kind == .spiral ? 0.0004 : 0.0008)
        dl.tap(d); var yl = dl.ol, yr = dl.or
        switch kind {
        case .hpf: a += k900 * (yl - a); b += k900 * (yr - b); yl -= a; yr -= b
        case .lpf: a += k1400 * (yl - a); b += k1400 * (yr - b); yl = a; yr = b
        case .crush:
            // the crunch goes on what you hear only; the repeats stay clean so they fade to silence
            cnt += 1; if cnt >= 6 { cnt = 0; hl = (yl * 12).rounded() / 12; hr = (yr * 12).rounded() / 12 }
            dl.push(il * send + (yl * 0.8 + yr * 0.2) * fb * 0.9, ir * send + (yr * 0.8 + yl * 0.2) * fb * 0.9)
            ol = hl; or = hr; return
        case .dub:
            a += k1300 * (yl - a); b += k1300 * (yr - b); c += k140 * (a - c); e += k140 * (b - e)
            yl = tanh((a - c) * 1.5) / 1.5; yr = tanh((b - e) * 1.5) / 1.5
        case .spiral: a += k250 * (yl - a); b += k250 * (yr - b); yl = tanh(yl - a); yr = tanh(yr - b)
        case .bpf: // the boost is for what you hear; the repeats get the plain band so they fade
            a += k1300 * (yl - a); b += k1300 * (yr - b); c += k250 * (a - c); e += k250 * (b - e)
            dl.push(il * send + ((a - c) * 0.8 + (b - e) * 0.2) * fb, ir * send + ((b - e) * 0.8 + (a - c) * 0.2) * fb)
            ol = (a - c) * 1.4; or = (b - e) * 1.4; return
        case .clean: break
        }
        dl.push(il * send + (yl * 0.8 + yr * 0.2) * fb, ir * send + (yr * 0.8 + yl * 0.2) * fb)
        ol = yl; or = yr
    }
}

final class FDN {
    let len: [Int]; var bufs: [UnsafeMutablePointer<Float>]; var sizes: [Int]
    var w = [Int](repeating: 0, count: 8), dly = [Int](repeating: 0, count: 8)
    var g = [Float](repeating: 0, count: 8), lp = [Float](repeating: 0, count: 8), v = [Float](repeating: 0, count: 8)
    var on = false, send: Float = 0, ol: Float = 0, or: Float = 0
    let damp: Float, sr: Float
    init(sr: Float) {
        self.sr = sr
        len = [1031, 1327, 1523, 1871, 2053, 2311, 2539, 2803].map { Int((Float($0) * sr / 44100).rounded()) }
        sizes = len.map { $0 * 3 + 2 } // room for the biggest space setting (2.4x)
        bufs = sizes.map { let p = UnsafeMutablePointer<Float>.allocate(capacity: $0); p.initialize(repeating: 0, count: $0); return p }
        dly = len; damp = 1 - exp(-TAU * 5000 / sr)
    }
    func config(_ size: Float, _ rt60: Float) {
        for i in 0..<8 {
            dly[i] = min(sizes[i] - 2, max(8, Int((Float(len[i]) * size).rounded()))) // never read outside the buffer
            g[i] = pow(10, -3 * Float(dly[i]) / (sr * rt60))
        }
    }
    @inline(__always) func step(_ il: Float, _ ir: Float, _ extra: Float) {
        send += ((on ? 1 : 0) - send) * 0.002
        var s: Float = 0
        for i in 0..<8 {
            var p = w[i] - dly[i]; if p < 0 { p += sizes[i] }
            lp[i] += damp * (bufs[i][p] - lp[i]); v[i] = lp[i]; s += v[i]
        }
        s *= 0.25
        let inp = ((il + ir) * 0.5 * send + extra) * 0.35
        for i in 0..<8 {
            bufs[i][w[i]] = (v[i] - s) * g[i] + ((i & 1) == 1 ? -inp : inp)
            w[i] += 1; if w[i] == sizes[i] { w[i] = 0 }
        }
        ol = (v[0] - v[2] + v[4] - v[6]) * 0.6; or = (v[1] - v[3] + v[5] - v[7]) * 0.6
    }
}

final class OctaveUp {
    let n: Int; let b: UnsafeMutablePointer<Float>; var w = 0, f: Float = 0; let win: Float
    init(sr: Float) { n = Int(0.2 * sr); b = .allocate(capacity: n); b.initialize(repeating: 0, count: n); win = (0.06 * sr).rounded() }
    @inline(__always) func rd(_ d: Float) -> Float {
        var p = Float(w) - d; if p < 0 { p += Float(n) }
        let i = Int(p), fr = p - Float(i), j = i + 1 == n ? 0 : i + 1
        return b[i] + (b[j] - b[i]) * fr
    }
    @inline(__always) func step(_ x: Float) -> Float {
        b[w] = x; w += 1; if w == n { w = 0 }
        f -= 1 / win; if f < 0 { f += 1 }
        let f2 = (f + 0.5).truncatingRemainder(dividingBy: 1)
        return rd(1 + f * win) * (1 - abs(2 * f - 1)) + rd(1 + f2 * win) * (1 - abs(2 * f2 - 1))
    }
}

// DJ sounds, synthesized here: 4 air horn, 5 laser
func synthFX(_ name: Int, sr: Float) -> [Float] {
    let len = Int(sr * (name == 4 ? 0.55 : 0.4)); var o = [Float](repeating: 0, count: len)
    var bq = Biquad(); bq.set(.bp, 1600, 0.9, sr); var p1: Float = 0, p2: Float = 0, p3: Float = 0
    for i in 0..<len {
        let t = Float(i) / sr
        if name == 4 {
            let drop: Float = t > 0.45 ? 1 - (t - 0.45) * 1.5 : 1
            p1 += 392 * drop / sr; p2 += 494 * drop / sr; p3 += 588 * drop / sr
            let saw = (2 * (p1 - p1.rounded(.down)) - 1) + (2 * (p2 - p2.rounded(.down)) - 1) + 0.7 * (2 * (p3 - p3.rounded(.down)) - 1)
            let env = min(1, t / 0.01) * (t > 0.48 ? max(0, 1 - (t - 0.48) / 0.07) : 1)
            o[i] = tanh(bq.L(saw) * 2.5) * env
        } else {
            p1 += (150 + 2850 * exp(-t * 14)) / sr
            o[i] = (sin(TAU * p1) + 0.35 * sin(TAU * p1 * 2.01)) * exp(-t * 7)
        }
    }
    let pk = o.map { abs($0) }.max() ?? 1
    return o.map { $0 * 0.85 / pk }
}

// bank B kit (RMX BANK button): 808 kick, rim snare, big clap, open hat. Synthesized here too.
func synthDrumB(_ name: Int, sr: Float) -> [Float] {
    let len = Int(sr * [1.1, 0.25, 0.6, 0.45][name]); var o = [Float](repeating: 0, count: len)
    var bq = Biquad(); var ph: Float = 0
    if name == 1 { bq.set(.bp, 1800, 3, sr) }; if name == 2 { bq.set(.bp, 1000, 0.9, sr) }; if name == 3 { bq.set(.hp, 6000, 0.7, sr) }
    for i in 0..<len {
        let t = Float(i) / sr, nz = Float.random(in: -1...1)
        switch name {
        case 0: ph += TAU * (42 + 60 * exp(-t * 40)) / sr; o[i] = tanh(1.3 * sin(ph) * exp(-t * 2.6))
        case 1: ph += TAU * 820 / sr; o[i] = sin(ph) * exp(-t * 45) * 0.7 + bq.L(nz) * exp(-t * 60)
        case 2:
            var e: Float = 0
            for st: Float in [0, 0.008, 0.017, 0.026] where t >= st { e += exp(-(t - st) * 160) }
            if t >= 0.035 { e += 0.9 * exp(-(t - 0.035) * 7) }
            o[i] = bq.L(nz) * e
        default: o[i] = bq.L(nz) * exp(-t * 9)
        }
    }
    let pk = o.map { abs($0) }.max() ?? 1
    return o.map { $0 * 0.9 / pk }
}

// drums: synthesized here, nothing sampled
func synthDrum(_ name: Int, sr: Float) -> [Float] {
    let secs: [Float] = [0.5, 0.35, 0.4, 0.15]
    let len = Int(sr * secs[name]); var o = [Float](repeating: 0, count: len)
    var bq = Biquad(); var ph: Float = 0
    if name == 2 { bq.set(.bp, 1200, 1.2, sr) }; if name == 3 { bq.set(.hp, 7000, 0.8, sr) }; if name == 1 { bq.set(.hp, 1200, 0.7, sr) }
    for i in 0..<len {
        let t = Float(i) / sr, nz = Float.random(in: -1...1)
        switch name {
        case 0: ph += TAU * (46 + 110 * exp(-t * 28)) / sr; o[i] = tanh(1.6 * (sin(ph) * exp(-t * 6) + nz * exp(-t * 350) * 0.25))
        case 1: ph += TAU * 185 / sr; o[i] = sin(ph) * exp(-t * 22) * 0.55 + bq.L(nz) * exp(-t * 13) * 0.9
        case 2:
            var e: Float = 0
            for s: Float in [0, 0.011, 0.022] where t >= s { e += exp(-(t - s) * 190) }
            if t >= 0.03 { e += 0.7 * exp(-(t - 0.03) * 16) }
            o[i] = bq.L(nz) * e
        default: o[i] = bq.L(nz) * exp(-t * 48)
        }
    }
    let pk = o.map { abs($0) }.max() ?? 1
    return o.map { $0 * 0.9 / pk }
}

enum FX: Int, CaseIterable {
    case r1, r2, r4, r8, r16, hpfecho, lpfecho, crushecho, riser, noise, trem, pitch, delay, spiral, dub, reverb, shimmer
    case horn, siren, laser, rewind, brake // new ones go at the end so saved layouts keep working
    case r32
    case stut2, stut4, stut8, stut16, buildup, echoout, own1, own2, own3, own4
    case bpfecho, spiralDown, reverbUp, reverbDown // the RMX-1000 ones that were missing
    var name: String {
        ["Roll 1/1", "Roll 1/2", "Roll 1/4", "Roll 1/8", "Roll 1/16", "HPF Echo", "LPF Echo", "Crush Echo", "Noise", "White Noise",
         "Tremolo", "Pitch", "Echo", "Spiral Up", "Dub Echo", "Reverb", "Shimmer", "Air Horn", "Siren", "Laser", "Back Spin", "Vinyl Brake", "Roll 1/32",
         "Stutter 1/2", "Stutter 1/4", "Stutter 1/8", "Stutter 1/16", "Build-Up", "Release Echo", "My Sound 1", "My Sound 2", "My Sound 3", "My Sound 4",
         "BPF Echo", "Spiral Down", "Reverb Up", "Reverb Down"][rawValue]
    }
    var rollBeats: Double? {
        switch self { case .r1: return 4; case .r2: return 2; case .r4: return 1; case .r8: return 0.5; case .r16: return 0.25; case .r32: return 0.125; default: return nil }
    }
    static let rollChoices: [FX] = [.r1, .r2, .r4, .r8, .r16]
    var stutterBeats: Double? { switch self { case .stut2: return 0.5; case .stut4: return 0.25; case .stut8: return 0.125; case .stut16: return 0.0625; default: return nil } }
    var ownSlot: Int? { switch self { case .own1: return 0; case .own2: return 1; case .own3: return 2; case .own4: return 3; default: return nil } }
    static let own: [FX] = [.own1, .own2, .own3, .own4]
    // the effect-pad menu, in groups (rolls have their own row)
    // exactly the RMX-1000's effects, in its own sections
    static let groups: [(String, [FX])] = [
        ("Build Up", [.bpfecho, .delay, .riser, .spiral, .reverbUp]),
        ("Break Down", [.hpfecho, .lpfecho, .crushecho, .spiralDown, .reverbDown]),
        ("Release", [.rewind, .echoout, .brake]),
    ]
    static let rmx: Set<FX> = Set(groups.flatMap { $0.1 })
}
extension Array { subscript(safe i: Int) -> Element? { i >= 0 && i < count ? self[i] : nil } }

extension FX {
    // one line for beginners, shown on hover and behind the ? buttons
    var help: String {
        switch self {
        case .r1: return "Hold: plays the drum once every bar (4 beats)."
        case .r2: return "Hold: plays the drum every 2 beats."
        case .r4: return "Hold: plays the drum on every beat."
        case .r8: return "Hold: plays the drum twice per beat. The classic build-up roll."
        case .r16: return "Hold: plays the drum 4 times per beat. Fast, tense roll."
        case .r32: return "Hold: plays the drum 8 times per beat. A buzz-roll right before a drop."
        case .bpfecho: return "Build up: echoes the music through a narrow, telephone-like filter."
        case .spiralDown: return "Break down: an echo that slows down and drops in pitch the longer you hold it."
        case .reverbUp: return "Build up: the reverb grows bigger and louder the longer you hold it."
        case .reverbDown: return "Break down: the music melts away into reverb. Let go to bring it back."
        case .hpfecho: return "Echoes the music. Each repeat gets thinner. Let go and the echo fades out on its own."
        case .lpfecho: return "Echoes the music. Each repeat gets darker and more muffled."
        case .crushecho: return "Echoes the music with a gritty, lo-fi, crunchy sound."
        case .delay: return "Build up: a clean echo in time with the beat."
        case .dub: return "A warm, dark, reggae-style echo that keeps going."
        case .spiral: return "Build up: an echo that speeds up and rises in pitch the longer you hold it."
        case .reverb: return "Makes the music sound like it is in a huge room. Great for a break."
        case .shimmer: return "A bright, dreamy reverb that floats an octave up."
        case .riser: return "Build up: white noise sweeps up and the bass thins out. Let go right on the drop."
        case .noise: return "Adds a burst of white noise while held."
        case .trem: return "Chops the volume up and down in time with the beat."
        case .pitch: return "Hold while rolling: the drum rolls rise in pitch, like a build-up."
        case .horn: return "One air horn blast per hit."
        case .siren: return "A siren that rises and falls in time while held."
        case .laser: return "A laser zap per hit."
        case .rewind: return "Release: spins the track backwards like a DJ back spin. Let go and the music comes straight back."
        case .brake: return "Release: slows the track to a stop like a turntable. Let go and the music comes straight back."
        case .stut2: return "Hold: repeats the last half-beat of the song over and over. Let go to carry on."
        case .stut4: return "Hold: repeats a quarter-beat slice of the song, a fast stutter."
        case .stut8: return "Hold: repeats a tiny slice of the song, a machine-gun stutter."
        case .stut16: return "Hold: repeats a very tiny slice, it turns into a buzz."
        case .buildup: return "Hold for a full build-up: rolls speed up, the bass thins out, noise rises. Let go on the drop."
        case .echoout: return "Release: the song echoes out to silence while held. Let go to bring the music back."
        case .own1, .own2, .own3, .own4: return "Plays your own sound once per hit."
        }
    }
    var icon: String {
        switch self {
        case .r1, .r2, .r4, .r8, .r16, .r32: return "circle.grid.2x2.fill"
        case .hpfecho: return "chevron.up.circle"          // filter sweeps up
        case .lpfecho: return "chevron.down.circle"        // filter sweeps down
        case .crushecho: return "rectangle.compress.vertical"
        case .delay: return "wave.3.right"                 // plain echo
        case .dub: return "repeat"
        case .spiral: return "tornado"
        case .reverb: return "water.waves"
        case .shimmer: return "sparkles"
        case .riser: return "wind"
        case .noise: return "waveform"
        case .trem: return "metronome"
        case .pitch: return "arrow.up"
        case .horn: return "megaphone.fill"
        case .siren: return "light.beacon.max.fill"
        case .laser: return "bolt.fill"
        case .rewind: return "backward.fill"
        case .brake: return "stop.circle.fill"
        case .stut2, .stut4, .stut8, .stut16: return "repeat.1"
        case .buildup: return "chart.line.uptrend.xyaxis"
        case .echoout: return "speaker.wave.2.circle"
        case .own1, .own2, .own3, .own4: return "star.fill"
        case .bpfecho: return "scope"
        case .spiralDown: return "hurricane"
        case .reverbUp: return "water.waves.and.arrow.up"
        case .reverbDown: return "water.waves.and.arrow.down"
        }
    }
}

struct Event {
    enum Kind: UInt8 { case none, padOn, padOff, knob, vol, offset, tap, auto, scale, clock, grid, drum, rec, snap, setBpm, oneRoll, link, metro,
                       relAmt, tapDrum, xHold, xMute, bank, overdub, odClear, divide, fxSrc, isoOn, isoMode, isoKnob }
    var kind: Kind = .none; var id = 0; var a: Double = 0; var b: Double = 0
}

final class Engine {
    let sr: Float
    // tempo grid
    var n: Double = 0, bpm: Double = 120, gridT0: Double = 0, gridBeat: Double = 0, offset: Double = 0
    var tapMode = false, mult: Double = 1, clockBpm: Double = 0
    var snap = true // rolls wait for the next beat before they start
    var oneRoll = true // a new roll pad takes over the running roll in step, instead of starting over
    var linkClock: LinkClock? // set by the app; used when linked is true
    var linked = false // rekordbox is in the Link session: its beats are the grid
    // the grid glides toward the newest tempo estimate (or Link) instead of jumping, so rolls never stutter
    var tgtOn = false, tgtT0: Double = 0, tgtBeat: Double = 0, tgtBpm: Double = 120
    var lastHitBeat: Double = -1e9
    // RMX X-PAD extras
    var xHold = false, xMute = false, bankB = false, overdubOn = false, divideMode = false
    var pattern = [UInt8](repeating: 0, count: 16), lastStep = Int.min, skipStep = -1, skipMask: UInt8 = 0
    var baseDiv: Double = 1, rollStartBeat: Double = 0
    // RMX FX SOURCE: what goes through Isolate and Scene FX
    var inputFX = true, xpadFX = false
    // RMX RELEASE FX lever: how far it is pulled (pads pull it all the way)
    var relAmt: Float = 1
    // RMX ISOLATE FX: low/mid/high bands, each -1 (left) ... +1 (right)
    enum IsoMode: Int { case isolator, cutAdd, transRoll, gateDrive }
    var isoOn = false, isoMode = IsoMode.isolator, iso: [Float] = [0, 0, 0]
    private var xo = [Biquad](repeating: Biquad(), count: 8) // Isolate crossover, 24 dB/oct at 250 Hz and 3 kHz: lp,lp,hp,hp @250 then lp,lp,hp,hp @3k
    private var isoG: [Float] = [1, 1, 1], isoEnv: [Float] = [0, 0, 0]
    private var isoDL: [DelayLine] = []
    private var sceneHp = Biquad(), sceneLp = Biquad(), sceneHpOn = false, sceneLpOn = false
    // metronome: a click on every beat, higher on beat 1 of the bar
    var metro = false, metroVol: Float = 0.5, lastClickBeat: Double = -1, clickEnv: Float = 0, clickPh: Float = 0, clickFreq: Float = 1200
    var k: [Float] = [0.8, 0.5, 0.4, 0.55, 0.6, 0.5, 0.5, 0.5] // drums, pitch, echo time, feedback, fx level, space, filter, (spare)
    var vol: Float = 1
    // sounds
    var drums: [[Float]]; var drum = 1 // 0-3 drums, 4 horn, 5 laser, 6-9 your own sounds, 10-13 bank B drums
    struct Voice { var buf = 0; var p: Float = 0; var rate: Float = 1; var g: Float = 0; var live = false; var fading = false }
    var voices = [Voice](repeating: Voice(), count: 24), nextVoice = 0 // enough that 1/32 rolls never cut a hit short
    var held = [Bool](repeating: false, count: FX.allCases.count)
    private var holds = [Int](repeating: 0, count: FX.allCases.count) // the same effect can be on two pads: it stops when the last one is let go
    var rollStack = [Int](repeating: -1, count: 8), rollDepth = 0
    var rollDiv: Double = 0, rollNext: Double = 0, rolling = false
    var pitchRise: Float = 0
    // effects
    let hpf: Echo, lpf: Echo, crush: Echo, delay: Echo, spiral: Echo, dub: Echo, bpf: Echo, spiralDn: Echo
    let rev: FDN, shim: FDN, oct: OctaveUp, revUp: FDN, revDn: FDN
    var spiralDnT: Float = 0, revUpT: Float = 0, rvDnOn = false
    var shimFb: Float = 0, djf = Biquad(), djOn = false, riserHp = Biquad(), noiseHp = Biquad(), riseNz = Biquad()
    // track tricks: the track is read back from this tape at a changing speed
    let tape: DelayLine; var tapeD: Float = 0, tapeRate: Float = 1, tapeGain: Float = 1, brakeOn = false, rewindOn = false
    var sirenEnv: Float = 0, sirenPh: Float = 0
    var stutOn = false, stutStart: Double = 0, stutLen: Double = 1
    var buildOn = false, buildStart: Double = 0
    var eoOn = false, eoT: Float = 0, dryG: Float = 1; let outEcho: Echo
    var noiseEnv: Float = 0, tremEnv: Float = 0, riser: Float = 0, riserOn = false, spiralT: Float = 0
    let kLow: Float
    // tempo detection feed: onset strength per hop, read by Tempo on another thread
    let hop = 256, ow: Int, fr: Double
    let ons: UnsafeMutablePointer<Float>
    var fc = 0, hc = 0, eLo: Float = 0, eAll: Float = 0, lp1: Float = 0, lp2: Float = 0, pLo: Float = 0, pAll: Float = 0
    // stats for the UI (written here, read by the UI: a torn read only shows a stale number)
    var statBeat: Double = 0, pkIn: Float = 0, pkOut: Float = 0, locked = false
    // recording: audio thread writes, recorder thread reads
    let recCap: Int; let recL: UnsafeMutablePointer<Float>; let recR: UnsafeMutablePointer<Float>
    var recW = 0, recOn = false
    // control events from the UI and MIDI threads
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private var pending = [Event](repeating: Event(), count: 256), pendingCount = 0
    private var local = [Event](repeating: Event(), count: 256)
    private var pendingOwn = [[Float]?](repeating: nil, count: 4)
    // any thread: load your own sound into slot 0-3
    func setOwn(_ k: Int, _ buf: [Float]) { os_unfair_lock_lock(lock); pendingOwn[k] = buf; os_unfair_lock_unlock(lock) }

    init(sampleRate: Double) {
        sr = Float(sampleRate)
        drums = (0..<4).map { synthDrum($0, sr: Float(sampleRate)) } + [synthFX(4, sr: Float(sampleRate)), synthFX(5, sr: Float(sampleRate))] + Array(repeating: [Float](repeating: 0, count: 2), count: 4) + (0..<4).map { synthDrumB($0, sr: Float(sampleRate)) } // 10-13 bank B
        tape = DelayLine(Int(8 * sampleRate)); outEcho = Echo(.lpf, sr: Float(sampleRate))
        isoDL = (0..<3).map { _ in DelayLine(Int(sampleRate)) }
        for i in 0..<8 { xo[i].set(i % 4 < 2 ? .lp : .hp, i < 4 ? 250 : 3000, 0.7071, sr) }
        hpf = Echo(.hpf, sr: sr); lpf = Echo(.lpf, sr: sr); crush = Echo(.crush, sr: sr)
        delay = Echo(.clean, sr: sr); spiral = Echo(.spiral, sr: sr); dub = Echo(.dub, sr: sr)
        rev = FDN(sr: sr); shim = FDN(sr: sr); oct = OctaveUp(sr: sr); revUp = FDN(sr: sr); revDn = FDN(sr: sr)
        bpf = Echo(.bpf, sr: sr); spiralDn = Echo(.spiral, sr: sr)
        noiseHp.set(.hp, 2500, 0.7, sr)
        kLow = 1 - exp(-TAU * 120 / sr)
        fr = sampleRate / 256; ow = Int((6 * fr).rounded())
        ons = .allocate(capacity: ow); ons.initialize(repeating: 0, count: ow)
        recCap = Int(sampleRate) * 20
        recL = .allocate(capacity: recCap); recR = .allocate(capacity: recCap)
        recL.initialize(repeating: 0, count: recCap); recR.initialize(repeating: 0, count: recCap)
        lock = .allocate(capacity: 1); lock.initialize(to: os_unfair_lock())
    }

    // any thread
    func post(_ e: Event) {
        os_unfair_lock_lock(lock)
        if pendingCount < pending.count { pending[pendingCount] = e; pendingCount += 1 }
        os_unfair_lock_unlock(lock)
    }

    var spb: Double { Double(sr) * 60 / bpm }
    @inline(__always) func beatAt(_ s: Double) -> Double { gridBeat + (s - offset - gridT0) / spb }
    // move the grid anchor to sample t without renumbering beats
    func anchor(_ t: Double, _ newBpm: Double, keep: Double) {
        let kf = beatAt(t + offset), idx = kf.rounded(), e = kf - idx
        bpm = newBpm; gridBeat = idx; gridT0 = t - (abs(e) < 0.2 ? keep * e * spb : 0)
    }

    private func handle(_ e: Event) {
        switch e.kind {
        case .padOn: press(e.id)
        case .padOff: release(e.id)
        case .knob: k[e.id] = Float(e.a)
        case .vol: vol = Float(e.a)
        case .offset: offset = e.a * Double(sr) / 1000
        case .drum: drum = e.id
        case .auto: tapMode = false; taps = 0; mult = 1; tgtOn = false
        case .scale: mult *= e.a; let bp = beatAt(n); bpm = clampd(bpm * e.a, 60, 200); gridBeat = bp; gridT0 = n - offset
        case .clock: clockBpm = e.a
        case .grid: // a new tempo estimate: set it as the target, keeping today's beat numbering
            if !tapMode && !linked {
                let kf = beatAt(e.a + offset)
                tgtT0 = e.a; tgtBeat = kf.rounded(); tgtBpm = e.b
                if !tgtOn { tgtOn = true; anchor(e.a, e.b, keep: 0) } // first lock: jump straight there
            }
        case .tap: tap(lat: e.a)
        case .rec: recOn = e.a > 0
        case .snap: snap = e.a > 0
        case .oneRoll: oneRoll = e.a > 0
        case .relAmt: relAmt = Float(clampd(e.a, 0, 1))
        case .tapDrum: drum = e.id; let g = k[0]; voices[nextVoice] = Voice(buf: kitBuf(e.id), p: 0, rate: pitchRate, g: g, live: true); nextVoice = (nextVoice + 1) % voices.count; record(kitBuf(e.id))
        case .xHold: xHold = e.a > 0; if !xHold && rollDepth == 0 && !buildOn { rolling = false }
        case .xMute: xMute = e.a > 0
        case .bank: bankB = e.a > 0
        case .overdub: overdubOn = e.a > 0
        case .odClear: for i in 0..<16 { pattern[i] = 0 }
        case .divide: divideMode = e.a > 0
        case .fxSrc: inputFX = e.a > 0; xpadFX = e.b > 0
        case .isoOn: isoOn = e.a > 0
        case .isoMode: isoMode = IsoMode(rawValue: e.id) ?? .isolator
        case .isoKnob: if (0..<3).contains(e.id) { iso[e.id] = Float(clampd(e.a, -1, 1)) }
        case .metro: metro = e.a > 0; metroVol = Float(e.b); lastClickBeat = beatAt(n).rounded(.down)
        case .link: linked = e.a > 0; if linked { tapMode = false }; tgtOn = false
        case .setBpm: tgtOn = false; let bp = beatAt(n); bpm = clampd(e.a, 60, 200); gridBeat = bp; gridT0 = n - offset; tapMode = true // typed in: stop auto-following
        case .none: break
        }
    }
    private var tapTimes = [Double](repeating: 0, count: 8), taps = 0
    private func tap(lat: Double) {
        let t = n - lat * Double(sr)
        if taps > 0 && t - tapTimes[min(taps, 8) - 1] > Double(sr) * 2 { taps = 0 }
        if taps == 8 { for i in 0..<7 { tapTimes[i] = tapTimes[i + 1] }; taps = 7 }
        tapTimes[taps] = t; taps += 1; tapMode = true; tgtOn = false
        let nb = taps >= 2 ? clampd(Double(sr) * 60 * Double(taps - 1) / (tapTimes[taps - 1] - tapTimes[0]), 60, 200) : bpm
        anchor(t - offset, nb, keep: 0)
    }
    var onHit: ((Double) -> Void)? // self-test only
    func kitBuf(_ d: Int) -> Int { bankB ? 10 + d : d }
    var pitchRate: Float { pow(2, ((k[1] - 0.5) * 24 + pitchRise) / 12) }
    // OVERDUB: a one-bar loop of 16 steps; each hit is stored on the nearest step
    private func record(_ buf: Int) {
        guard overdubOn, buf < 4 || (10..<14).contains(buf) else { return }
        let bit = UInt8(1 << (buf < 4 ? buf : buf - 6))
        let st = Int((beatAt(n) * 4).rounded()), s16 = ((st % 16) + 16) % 16
        pattern[s16] |= bit
        if st > Int((beatAt(n) * 4).rounded(.down)) { skipStep = s16; skipMask = bit } // rounded forward: don't play it twice this pass
    }
    private func oneShot(_ buf: Int, _ g: Float) {
        voices[nextVoice] = Voice(buf: buf, p: 0, rate: 1, g: g, live: true); nextVoice = (nextVoice + 1) % voices.count
    }
    private func hit() {
        onHit?(n); lastHitBeat = beatAt(n); record(kitBuf(drum))
        let rate = pitchRate
        voices[nextVoice] = Voice(buf: kitBuf(drum), p: 0, rate: rate, g: k[0], live: true); nextVoice = (nextVoice + 1) % voices.count
    }
    private func startRoll(_ d: Double) {
        let bp = beatAt(n)
        if snap {
            // start on the next beat (or right now if we are only just past one)
            let lo = bp.rounded(.down)
            if bp - lo < min(0.12, 0.45 * d) { hit(); rollNext = lo + d * ((bp - lo) / d + 0.5).rounded(.up) } else { rollNext = lo + 1 }
        } else {
            // start right away, then fall onto the grid
            hit(); rollNext = (bp / d).rounded(.down) * d + d
            if rollNext - bp < 0.5 * d { rollNext += d }
        }
        rollDiv = d; baseDiv = d; rollStartBeat = bp; rolling = true
    }
    // change speed mid-roll: keep the grid. The hit that is already sounding rings out naturally (cutting it is a hiccup).
    private func switchRoll(_ d: Double) {
        guard d != rollDiv else { return }
        let bp = beatAt(n)
        rollDiv = d; baseDiv = d; rollStartBeat = bp; rollNext = (bp / d).rounded(.down) * d + d
        if rollNext - lastHitBeat < 0.5 * d { rollNext += d } // never right on top of the last hit
    }
    private var lastStutter: FX = .stut4
    private func startStutter(_ fx: FX) {
        let lb = fx.stutterBeats!, len = lb * spb, bp = beatAt(n)
        let gridStart = gridT0 + offset + ((bp / lb).rounded(.down) * lb - gridBeat) * spb // the slice that just started
        stutLen = len; stutStart = snap && gridStart <= n && n - gridStart < len ? gridStart : n; stutOn = true
    }
    private func press(_ id: Int) {
        guard let fx = FX(rawValue: id) else { return }
        holds[id] += 1; held[id] = true
        if holds[id] > 1 { return } // already on from another pad
        if let d = fx.rollBeats {
            rollStack[min(rollDepth, 7)] = id; rollDepth = min(rollDepth + 1, 8)
            if oneRoll && rolling { switchRoll(d) } else { startRoll(d) }
            return
        }
        switch fx {
        case .hpfecho: hpf.on = true
        case .lpfecho: lpf.on = true
        case .crushecho: crush.on = true
        case .delay: delay.on = true
        case .spiral: spiral.on = true; spiralT = 0
        case .dub: dub.on = true
        case .reverb: rev.on = true
        case .shimmer: shim.on = true
        case .riser: if !riserOn { riser = 0 }; riserOn = true // already rising from the build-up: keep going
        case .horn: oneShot(4, 0.4 + k[4] * 0.6)
        case .laser: oneShot(5, 0.4 + k[4] * 0.6)
        case .brake: if !brakeOn && !rewindOn { tapeRate = 1; tapeGain = 1 }; brakeOn = true; rewindOn = false // carry on from wherever the track is
        case .rewind: if !brakeOn && !rewindOn { tapeRate = 1; tapeGain = 1 }; rewindOn = true; brakeOn = false
        case .stut2, .stut4, .stut8, .stut16: startStutter(fx); lastStutter = fx
        case .buildup:
            buildOn = true; buildStart = beatAt(n); if !riserOn { riser = 0 }; riserOn = true
            if oneRoll && rolling { switchRoll(1) } else { startRoll(1) }
        case .echoout: eoOn = true; eoT = 0; outEcho.on = true
        case .bpfecho: bpf.on = true
        case .spiralDown: spiralDn.on = true; spiralDnT = 0
        case .reverbUp: revUp.on = true; revUpT = 0
        case .reverbDown: revDn.on = true; rvDnOn = true
        case .own1, .own2, .own3, .own4: oneShot(6 + fx.ownSlot!, 0.5 + k[4] * 0.5)
        default: break
        }
    }
    private func release(_ id: Int) {
        guard let fx = FX(rawValue: id), holds[id] > 0 else { return }
        holds[id] -= 1
        if holds[id] > 0 { return } // still held on another pad
        held[id] = false
        if fx.rollBeats != nil {
            let wasPlaying = rollDepth > 0 && rollStack[rollDepth - 1] == id
            var j = 0
            for i in 0..<rollDepth where rollStack[i] != id { rollStack[j] = rollStack[i]; j += 1 }
            rollDepth = j
            if buildOn { return } // the build-up owns the roll until it is let go
            if j == 0 && xHold { return } // HOLD: keep rolling
            if oneRoll && rolling && !wasPlaying && j > 0 { return } // let go of a pad underneath: the playing roll carries on untouched
            if j > 0, let d = FX(rawValue: rollStack[j - 1])?.rollBeats { oneRoll && rolling ? switchRoll(d) : startRoll(d) } else { rolling = false }
            return
        }
        switch fx {
        case .hpfecho: hpf.on = false
        case .lpfecho: lpf.on = false
        case .crushecho: crush.on = false
        case .delay: delay.on = false
        case .spiral: spiral.on = false
        case .dub: dub.on = false
        case .reverb: rev.on = false
        case .shimmer: shim.on = false
        case .riser: riserOn = buildOn // the build-up's noise keeps going
        case .pitch: if !buildOn { pitchRise = 0 }
        case .brake: brakeOn = false; rewindOn = held[FX.rewind.rawValue] // still holding Rewind: hand over to it
        case .rewind: rewindOn = false; brakeOn = held[FX.brake.rawValue]
        case .stut2, .stut4, .stut8, .stut16:
            stutOn = false
            // another stutter pad still held: go to that one (the most recently pressed if it is still down)
            let others = [FX.stut2, .stut4, .stut8, .stut16].filter { held[$0.rawValue] }
            if let next = others.contains(lastStutter) ? lastStutter : others.last { startStutter(next) }
        case .buildup:
            buildOn = false; riserOn = held[FX.riser.rawValue]
            if !held[FX.pitch.rawValue] { pitchRise = 0 }
            // back to the roll pad still held, at its own speed, or stop
            if rollDepth > 0, let d = FX(rawValue: rollStack[rollDepth - 1])?.rollBeats { oneRoll ? switchRoll(d) : startRoll(d) } else { rolling = false }
        case .echoout: eoOn = false; outEcho.on = false
        case .bpfecho: bpf.on = false
        case .spiralDown: spiralDn.on = false
        case .reverbUp: revUp.on = false
        case .reverbDown: revDn.on = false; rvDnOn = false
        default: break
        }
    }

    // one ISOLATE FX band. Left of centre and right of centre do the two halves of each mode.
    private func isoBand(_ b: Int, _ xl: Float, _ xr: Float, _ bp: Double) -> (Float, Float) {
        let v = iso[b], a = abs(v)
        if a < 0.02 { isoG[b] += (1 - isoG[b]) * 0.01; return (xl * isoG[b], xr * isoG[b]) }
        let dl = isoDL[b], ph = Float((bp * 4).truncatingRemainder(dividingBy: 1)), st = Int((bp * 4).rounded(.down))
        var g: Float = 1, yl = xl, yr = xr
        switch isoMode {
        case .isolator: g = v < 0 ? 1 - a : 1 + a // kill to boost
        case .cutAdd:
            if v < 0 { g = st & 1 == 1 ? 1 - a : 1 } // CUT: drop every other 16th of this band
            else { dl.tap(Float(spb * 0.5)); yl += dl.ol * a; yr += dl.or * a; dl.push(xl + dl.ol * a * 0.6, xr + dl.or * a * 0.6); g = 1 } // ADD: extra hits
        case .transRoll:
            if v < 0 { g = ph < 0.5 ? 1 : 1 - a } // TRANS: chop at 1/16
            else { dl.tap(Float(spb * 0.125)); yl = xl * (1 - a * 0.7) + dl.ol * a; yr = xr * (1 - a * 0.7) + dl.or * a; dl.push(xl + dl.ol * 0.85 * a, xr + dl.or * 0.85 * a) } // ROLL: repeats
        case .gateDrive:
            if v < 0 { // GATE: only the loud hits of this band get through
                isoEnv[b] = max(abs(xl) + abs(xr), isoEnv[b] * 0.9995); let thr = a * 0.25 * isoEnv[b]
                g = (abs(xl) + abs(xr)) > thr ? 1 : 1 - a
            } else { let d = 1 + a * 8; yl = tanh(xl * d) / (1 + a * 1.5); yr = tanh(xr * d) / (1 + a * 1.5) } // DRIVE
        }
        isoG[b] += (g - isoG[b]) * 0.02 // smooth, no clicks
        return (yl * isoG[b], yr * isoG[b])
    }

    // glide the grid toward a target beat for sample n: big errors jump, small ones are nudged a little each block
    private var clickDecayWood: Float { exp(-1 / (0.018 * sr)) }
    private func glide(to target: Double, bpm newBpm: Double, frames: Int) {
        let cur = beatAt(n), err = target - cur, blockBeats = Double(frames) / spb
        let step = abs(err) > 0.3 ? err : max(-0.04 * blockBeats, min(0.04 * blockBeats, err * 0.15)) // at most 4% faster or slower
        gridBeat = cur + step; gridT0 = n - offset; bpm = clampd(newBpm, 40, 250)
    }

    // audio thread. hostMicros: when this block reaches the speakers, on the Link clock (nil if unknown).
    // clickOut: where the metronome goes (the headphones); nil = mixed into the main output
    func process(inL: UnsafePointer<Float>?, inR: UnsafePointer<Float>?, outL: UnsafeMutablePointer<Float>, outR: UnsafeMutablePointer<Float>, frames: Int, hostMicros: Int64? = nil, clickOut: UnsafeMutablePointer<Float>? = nil) {
        if os_unfair_lock_trylock(lock) {
            let c = pendingCount
            for i in 0..<c { local[i] = pending[i] }
            pendingCount = 0
            for k in 0..<4 where pendingOwn[k] != nil { drums[6 + k] = pendingOwn[k]!; pendingOwn[k] = nil } // ponytail: the old buffer is freed on the audio thread, once per load
            os_unfair_lock_unlock(lock)
            for i in 0..<c { handle(local[i]) }
        }
        if linked, let lc = linkClock {
            // Link's beat for the moment this block is heard. The song itself comes through ROLLBOX about two
            // blocks after rekordbox sent it, so line the drums up with that, not with rekordbox's own clock.
            let delay = Int64(2 * Double(frames) / Double(sr) * 1e6)
            let (b, t) = hostMicros.map { lc.at($0 - delay) } ?? lc.now(ahead: 0)
            if t > 20 { glide(to: b - offset / spb, bpm: t, frames: frames) }
        } else if tgtOn && !tapMode {
            glide(to: tgtBeat + (n - offset - tgtT0) / (Double(sr) * 60 / tgtBpm), bpm: tgtBpm, frames: frames)
        }
        let spb = self.spb
        let echoBeats: Float = [0.25, 0.5, 0.75, 1][min(3, Int(k[2] * 4))], fb = 0.2 + k[3] * 0.65 // at most 0.85 kept per repeat: even full feedback dies out within about 10 seconds
        let wet = k[4] * 1.2, size = 0.5 + k[5] * 1.5, rt = 0.8 + k[5] * 7
        rev.config(size, rt); shim.config(size * 1.2, rt); revDn.config(size * 1.2, rt * 1.5)
        if revUp.on { revUpT = min(1, revUpT + Float(frames) / (4 * Float(spb))) }
        revUp.config(0.6 + revUpT * 1.4, 1 + revUpT * 8)
        let f = k[6]
        if f < 0.47 { djf.set(.lp, 20 * pow(1000, f / 0.47), 0.9, sr); djOn = true }
        else if f > 0.53 { djf.set(.hp, 20 * pow(250, (f - 0.53) / 0.47), 0.9, sr); djOn = true }
        else { djOn = false }
        let blk = Float(frames), fspb = Float(spb)
        if riserOn { riser = min(1, riser + blk / (8 * fspb)) }
        riserHp.set(.hp, 20 * pow(2, riser * 7), 0.7, sr); riseNz.set(.hp, 400 * pow(2, riser * 5), 0.7, sr)
        if !riserOn { riser = 0 }
        if buildOn {
            let t = beatAt(n) - buildStart
            rollDiv = t < 2 ? 1 : t < 4 ? 0.5 : t < 6 ? 0.25 : 0.125
            pitchRise = Float(min(12, t * 1.5))
        }
        if divideMode && rolling && !buildOn { // DIVIDE ROLL: twice as fast every bar while held
            rollDiv = max(0.03125, baseDiv / pow(2, ((beatAt(n) - rollStartBeat) / 4).rounded(.down)))
        }
        // Scene FX that cut sound (HPF / LPF Echo) also sweep the music itself, as far as the SCENE knob says
        let hpCut = 20 * pow(2, 7 * k[4] * hpf.send), lpCut = 20000 * pow(2, -6 * k[4] * lpf.send)
        sceneHpOn = hpCut > 25; sceneLpOn = lpCut < 19000
        if sceneHpOn { sceneHp.set(.hp, hpCut, 0.8, sr) }; if sceneLpOn { sceneLp.set(.lp, lpCut, 0.8, sr) }
        let wood = clickDecayWood
        if eoOn { eoT += blk; if eoT > fspb { outEcho.on = false } } // catch one beat, then let it ring
        if held[FX.pitch.rawValue] { pitchRise = min(24, pitchRise + 12 * blk / (4 * fspb)) }
        if spiral.on { spiralT = min(1, spiralT + blk / (4 * fspb)) }
        if spiralDn.on { spiralDnT = min(1, spiralDnT + blk / (4 * fspb)) }
        let dSpiralDn = fspb * min(1, pow(2, -4 + 4 * spiralDnT)) // 1/16 beat stretching out to a whole beat: pitch falls
        let dEcho = echoBeats * fspb, dDelay = 0.5 * fspb, dDub = 0.75 * fspb, dSpiral = fspb * max(1 / 16, pow(2, -4 * spiralT))
        let nzLvl = k[4] * 0.5, trem = held[FX.trem.rawValue], nz = held[FX.noise.rawValue], siren = held[FX.siren.rawValue]
        let nzRate = nz ? 1 / (0.25 * fspb) : 1 / fspb
        let lfoStep = TAU / sr * 0.3

        for i in 0..<frames {
            var l = inL?[i] ?? 0, r = inR?[i] ?? 0
            if abs(l) > pkIn { pkIn = abs(l) }
            // tempo detection feed
            let m = (l + r) * 0.5
            lp1 += kLow * (m - lp1); lp2 += kLow * (lp1 - lp2)
            eLo += lp2 * lp2; eAll += m * m; hc += 1
            if hc == hop {
                let lo = log(1 + 1000 * eLo / Float(hop)), all = log(1 + 1000 * eAll / Float(hop))
                ons[fc % ow] = max(0, lo - pLo) + 0.5 * max(0, all - pAll)
                pLo = lo; pAll = all; eLo = 0; eAll = 0; hc = 0; fc += 1
            }
            // track tricks: brake slows the track to a stop over one beat, rewind spins it backwards
            tape.push(l, r)
            if stutOn {
                let p = (n - stutStart).truncatingRemainder(dividingBy: stutLen), d = Float(n - (stutStart + p))
                if d >= 1 { tape.tap(d); l = tape.ol; r = tape.or }
                let edge = Float(min(p, stutLen - p)); if edge < 64 { l *= edge / 64; r *= edge / 64 } // no clicks at the loop seam
            } else if brakeOn || rewindOn || tapeD > 0 {
                if brakeOn { tapeRate = max(1 - relAmt, tapeRate - 1 / fspb) } // lever part-way: slows down part-way
                else if rewindOn { tapeRate = max(1 - 5 * relAmt, tapeRate - 5 / (0.75 * fspb)) }
                else { tapeD = 0; tapeRate = 1 }
                if brakeOn || rewindOn {
                    tapeD = min(Float(tape.n - 8), tapeD + 1 - tapeRate)
                    tapeGain += ((tapeD >= Float(tape.n - 8) ? 0 : 1) - tapeGain) * 0.01
                    tape.tap(max(1, tapeD)); l = tape.ol * tapeGain; r = tape.or * tapeGain
                }
            }
            // X-PAD: drums are made first so FX SOURCE can send them through the effects or around them
            let bp = beatAt(n)
            if rolling && rollNext - bp > max(rollDiv, 1) + 0.01 { rollNext = (bp / rollDiv).rounded(.up) * rollDiv } // tempo re-lock jumped: don't wait
            if rolling && bp >= rollNext {
                if bp - lastHitBeat > 0.45 * rollDiv { hit() } // too soon after the last hit: skip rather than flam
                rollNext += rollDiv
                if rollNext < bp { rollNext = (bp / rollDiv).rounded(.up) * rollDiv }
            }
            let step = Int((bp * 4).rounded(.down))
            if step != lastStep { // OVERDUB loop playback
                lastStep = step; let s16 = ((step % 16) + 16) % 16
                var mask = pattern[s16]; if s16 == skipStep { mask &= ~skipMask; skipStep = -1 }
                if mask != 0 { for bit in 0..<8 where mask & (1 << bit) != 0 { oneShot(bit < 4 ? bit : bit + 6, k[0]) } }
            }
            var ds: Float = 0
            for v in 0..<voices.count where voices[v].live {
                let b = drums[voices[v].buf], p = Int(voices[v].p)
                if p + 1 >= b.count { voices[v].live = false; continue }
                let smp = (b[p] + (b[p + 1] - b[p]) * (voices[v].p - Float(p))) * voices[v].g
                let isDrum = voices[v].buf < 4 || voices[v].buf >= 10
                if !(isDrum && xMute) { ds += smp } // MUTE silences the X-PAD, it keeps counting
                voices[v].p += voices[v].rate
                if voices[v].fading { voices[v].g *= 0.997; if voices[v].g < 1e-4 { voices[v].live = false } }
            }
            // FX SOURCE: the song and/or the drums go through Isolate and Scene FX; the rest goes around them
            let byL = (inputFX ? 0 : l) + (xpadFX ? 0 : ds), byR = (inputFX ? 0 : r) + (xpadFX ? 0 : ds)
            l = (inputFX ? l : 0) + (xpadFX ? ds : 0); r = (inputFX ? r : 0) + (xpadFX ? ds : 0)
            // echo out: catch the last beat in an echo, fade the song out under it
            outEcho.step(l, r, Float(0.75 * spb), 0.72)
            revDn.step(l, r, 0) // reverb down catches the music before it fades
            let duck = eoOn || rvDnOn
            let duckTo: Float = eoOn ? 1 - relAmt : 0
            dryG += ((duck ? duckTo : 1) - dryG) * (duck ? (rvDnOn ? 1 / fspb : 4 / fspb) : 0.002)
            if dryG < 0.999 { l *= dryG; r *= dryG }
            // dry path: DJ filter, riser HPF, tremolo
            if djOn { l = djf.L(l); r = djf.R(r) }
            if riser > 0 { l = riserHp.L(l); r = riserHp.R(r) }
            // ISOLATE FX: split into low / mid / high and treat each band by its knob
            if isoOn && (iso[0] != 0 || iso[1] != 0 || iso[2] != 0) {
                let loL = xo[1].L(xo[0].L(l)), loR = xo[1].R(xo[0].R(r)), upL = xo[3].L(xo[2].L(l)), upR = xo[3].R(xo[2].R(r))
                let bands: [(Float, Float)] = [(loL, loR), (xo[5].L(xo[4].L(upL)), xo[5].R(xo[4].R(upR))), (xo[7].L(xo[6].L(upL)), xo[7].R(xo[6].R(upR)))]
                var ol: Float = 0, orr: Float = 0
                for b in 0..<3 { let (bl, br) = isoBand(b, bands[b].0, bands[b].1, bp); ol += bl; orr += br }
                l = ol; r = orr
            }
            // Scene FX HPF / LPF Echo sweeps
            if sceneHpOn { l = sceneHp.L(l); r = sceneHp.R(r) }
            if sceneLpOn { l = sceneLp.L(l); r = sceneLp.R(r) }
            tremEnv += ((trem ? 1 : 0) - tremEnv) * 0.002
            if tremEnv > 1e-4 { let g = 1 - tremEnv * (0.5 - 0.5 * tanh(sin(TAU * Float((bp * 4).truncatingRemainder(dividingBy: 1))) * 6)); l *= g; r *= g }
            var yl = l, yr = r
            hpf.step(l, r, dEcho, fb); lpf.step(l, r, dEcho, fb); crush.step(l, r, dEcho, fb)
            bpf.step(l, r, dEcho, fb); spiralDn.step(l, r, dSpiralDn, 0.8); revUp.step(l, r, 0)
            let ru = revUpT * revUpT * 1.6
            yl += hpf.ol + lpf.ol + crush.ol + outEcho.ol + bpf.ol + (spiralDn.ol + revUp.ol * ru + revDn.ol * 1.3) * wet
            yr += hpf.or + lpf.or + crush.or + outEcho.or + bpf.or + (spiralDn.or + revUp.or * ru + revDn.or * 1.3) * wet
            delay.step(l, r, dDelay, 0.5); spiral.step(l, r, dSpiral, 0.82)
            dub.step(l, r, dDub * (1 + 0.002 * sin(lfoStep * Float(n.truncatingRemainder(dividingBy: Double(sr) / 0.3)))), 0.72)
            rev.step(l, r, 0)
            let sh = oct.step(shimFb) * 0.3; shim.step(l, r, sh); shimFb = (shim.ol + shim.or) * 0.5
            yl += (delay.ol + spiral.ol + dub.ol + rev.ol + shim.ol) * wet
            yr += (delay.or + spiral.or + dub.or + rev.or + shim.or) * wet
            yl += byL; yr += byR // what FX SOURCE sent around the effects
            // siren: rises and falls over two beats while held
            sirenEnv += ((siren ? 1 : 0) - sirenEnv) * 0.003
            if sirenEnv > 1e-4 {
                let f = 650 + 550 * (0.5 - 0.5 * cos(TAU * Float((bp / 2).truncatingRemainder(dividingBy: 1))))
                sirenPh += f / sr; if sirenPh > 1 { sirenPh -= 1 }
                let v = tanh(3 * sin(TAU * sirenPh)) * sirenEnv * (0.15 + k[4] * 0.25); yl += v; yr += v
            }
            // noise + riser
            noiseEnv += ((nz ? 1 : 0) - noiseEnv) * nzRate
            if noiseEnv > 1e-4 { let a = noiseEnv * nzLvl; yl += noiseHp.L(Float.random(in: -1...1)) * a; yr += noiseHp.R(Float.random(in: -1...1)) * a }
            if riser > 0 { let a = riser * riser * nzLvl * 1.2; yl += riseNz.L(Float.random(in: -1...1)) * a; yr += riseNz.R(Float.random(in: -1...1)) * a }
            // volume and a soft limit above 0.8
            yl *= vol; yr *= vol
            let sl = abs(yl), sr2 = abs(yr)
            if sl > 0.8 { yl = (yl < 0 ? -1 : 1) * (0.8 + 0.2 * tanh((sl - 0.8) / 0.2)) }
            if sr2 > 0.8 { yr = (yr < 0 ? -1 : 1) * (0.8 + 0.2 * tanh((sr2 - 0.8) / 0.2)) }
            if !yl.isFinite || !yr.isFinite { yl = 0; yr = 0 }
            outL[i] = yl; outR[i] = yr
            if abs(yl) > pkOut { pkOut = abs(yl) }
            if recOn { recL[recW] = yl; recR[recW] = yr; recW = recW + 1 == recCap ? 0 : recW + 1 }
            // metronome (never recorded)
            var click: Float = 0
            if metro {
                let bi = bp.rounded(.down)
                if bi != lastClickBeat { lastClickBeat = bi; clickEnv = 1; clickPh = 0; clickFreq = Int(bi).quotientAndRemainder(dividingBy: 4).remainder == 0 ? 1100 : 800 }
            }
            if clickEnv > 1e-4 { // woodblock: two wooden partials, a quick knock
                clickPh += clickFreq / sr; click = (sin(TAU * clickPh) + 0.45 * sin(TAU * clickPh * 2.76)) * clickEnv * clickEnv * metroVol * 0.5; clickEnv *= wood
            }
            if let co = clickOut { co[i] = click } else if click != 0 { outL[i] += click; outR[i] += click }
            n += 1
        }
        statBeat = beatAt(n)
    }
}
