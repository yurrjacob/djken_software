import Foundation

// Finds the BPM and where the beats fall, from the onset strengths the engine records.
// Runs off the audio thread once a second and hands the result back as a .grid event.
final class Tempo {
    let engine: Engine
    private var hist: [Double] = []
    init(engine: Engine) { self.engine = engine }

    func analyze() {
        let e = engine, N = e.ow, fc = e.fc // ponytail: reads the ring while the audio thread writes; at worst one onset is stale
        guard fc >= N else { return }
        var o = [Float](repeating: 0, count: N), mean: Float = 0
        for i in 0..<N { o[i] = e.ons[(fc + i) % N]; mean += o[i] }
        mean /= Float(N)
        var c = [Float](repeating: 0, count: N), energy: Float = 0
        for i in 0..<N { c[i] = o[i] - mean; energy += c[i] * c[i] }
        guard energy > 1e-6 else { return }
        let fr = e.fr, maxLag = Int((2 * fr * 60 / 80).rounded(.up)) + 2
        var ac = [Float](repeating: 0, count: maxLag + 1)
        for L in 1...maxLag { var s: Float = 0; for i in L..<N { s += c[i] * c[i - L] }; ac[L] = s / Float(N - L) }
        func at(_ x: Double) -> Float { let i = Int(x), f = Float(x - Double(i)); return i + 1 > maxLag ? 0 : ac[i] + (ac[i + 1] - ac[i]) * f }
        var best: Float = -1e9, bb = 120.0
        var b = 80.0
        while b <= 180 {
            let L = fr * 60 / b, z = log2(b / 125) / 0.8
            let s = (at(L) + 0.5 * at(2 * L) + 0.25 * at(L / 2)) * Float(0.75 + 0.25 * exp(-0.5 * z * z))
            if s > best { best = s; bb = b }
            b += 0.05
        }
        // phase: comb over the onsets at the coarse period
        var P = fr * 60 / (e.clockBpm > 0 ? e.clockBpm : bb), bph = 0.0, bs: Float = -1
        var ph = 0.0
        while ph < P {
            var s: Float = 0, x = ph
            while x < Double(N) { let i = Int(x.rounded()); if i < N { s += max(0, c[i]) }; x += P }
            if s > bs { bs = s; bph = ph }
            ph += 0.5
        }
        // refine: find the real onset peak near each predicted beat, fit a line through them
        var xs: [Double] = [], ys: [Double] = []
        var j = 0, x = bph
        while x < Double(N) {
            let a = max(1, Int((x - P / 4).rounded())), bnd = min(N - 2, Int((x + P / 4).rounded()))
            var m: Float = -1, mi = -1
            if a <= bnd { for i in a...bnd where o[i] > m { m = o[i]; mi = i } }
            if mi >= 0 && m > mean {
                let y0 = o[mi - 1], y2 = o[mi + 1], den = y0 - 2 * m + y2
                xs.append(Double(j)); ys.append(Double(mi) + (den < 0 ? Double(0.5 * (y0 - y2) / den) : 0))
            }
            j += 1; x += P
        }
        var lastFrame = bph + ((Double(N - 1) - bph) / P).rounded(.down) * P, refined = bb
        if xs.count >= 6 {
            let n = Double(xs.count), mx = xs.reduce(0, +) / n, my = ys.reduce(0, +) / n
            var sxy = 0.0, sxx = 0.0
            for i in 0..<xs.count { sxy += (xs[i] - mx) * (ys[i] - my); sxx += (xs[i] - mx) * (xs[i] - mx) }
            let slope = sxy / sxx
            if abs(slope / P - 1) < 0.03 { P = slope; refined = fr * 60 / slope; lastFrame = my + (xs.last! - mx) * slope }
        }
        hist.append(refined); if hist.count > 5 { hist.removeFirst() }
        let med = hist.sorted()[hist.count / 2], recent = hist.suffix(4)
        e.locked = e.clockBpm > 0 || (recent.count >= 4 && recent.max()! - recent.min()! < 0.3)
        guard !e.tapMode, e.locked || hist.count >= 3 || e.clockBpm > 0 else { return }
        let bpm = clampd(e.clockBpm > 0 ? e.clockBpm : (med * e.mult * 100).rounded() / 100, 60, 200)
        let t0 = (Double(fc - N) + lastFrame) * Double(e.hop) + Double(e.hop) * 0.5 - Double(e.sr) * 0.0026
        e.post(Event(kind: .grid, a: t0, b: bpm))
    }
}

// BPM of a whole song file, for practising over your own tracks.
// Onset strength every 5 ms, then a comb over its autocorrelation from 70 to 180 BPM.
// ponytail: one tempo for the whole song; songs that change tempo get their average-ish beat.
func detectBPM(_ x: [Float], sr: Double) -> Double? {
    let hop = max(1, Int(sr / 200)), skip = x.count > Int(sr * 60) ? Int(sr * 20) : 0 // skip a quiet intro on long songs
    let n = min((x.count - skip) / hop, 200 * 120)
    guard n > 200 * 8 else { return nil }
    var env = [Float](repeating: 0, count: n), prev: Float = 0
    for i in 0..<n {
        var e: Float = 0; let o = skip + i * hop
        for j in 0..<hop { let v = x[o + j]; e += v * v }
        let l = log(1 + 1000 * e / Float(hop)); env[i] = max(0, l - prev); prev = l
    }
    let mean = env.reduce(0, +) / Float(n); for i in 0..<n { env[i] -= mean }
    let maxLag = 4 * 172 + 2
    var ac = [Float](repeating: 0, count: maxLag + 1)
    for lag in 1...maxLag { var s: Float = 0; for i in 0..<(n - lag) { s += env[i] * env[i + lag] }; ac[lag] = s / Float(n - lag) }
    func at(_ l: Double) -> Float { let i = Int(l), f = Float(l - Double(i)); return i + 1 > maxLag ? 0 : ac[i] + (ac[i + 1] - ac[i]) * f }
    var best = 0.0, bestS = -Float.infinity
    for t in stride(from: 70.0, through: 180.0, by: 0.05) {
        let L = 12000 / t
        let s = at(L) + 0.5 * at(2 * L) + 0.25 * at(4 * L) + 0.25 * at(L / 2)
        if s > bestS { bestS = s; best = t }
    }
    guard best > 0 else { return nil }
    while best < 85 { best *= 2 }; while best > 170 { best /= 2 } // DJ range
    let r = best.rounded(); return abs(best - r) < 0.35 ? r : (best * 10).rounded() / 10
}
