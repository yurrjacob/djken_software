import SwiftUI
import AppKit
import AVFoundation
import UniformTypeIdentifiers

@main enum Main {
    static func main() {
        if CommandLine.arguments.contains("--selftest") { exit(SelfTest.run() ? 0 : 1) }
        if let i = CommandLine.arguments.firstIndex(of: "--snapshot"), i + 1 < CommandLine.arguments.count {
            MainActor.assumeIsolated { Snapshot.run(CommandLine.arguments[i + 1]) }; exit(0)
        }
        RollboxApp.main()
    }
}

struct RollboxApp: App {
    @StateObject private var m = Model()
    var body: some Scene {
        WindowGroup("ROLLBOX") {
            ContentView().environmentObject(m).environmentObject(m.updater)
                .frame(minWidth: 1100, minHeight: 740).preferredColorScheme(.dark)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 800)
    }
}

// `ROLLBOX --snapshot DIR`: renders each page at a few window sizes to PNGs (used to check the design)
enum Snapshot {
    @MainActor static func run(_ dir: String) {
        _ = NSApplication.shared
        let m = Model()
        m.bpmText = "124.0"; m.stateText = "LOCKED"; m.locked = true; m.beat = 1; m.padsOn[2] = true; m.padsOn[4] = true
        m.midiDevices = ["LPD8 mk2"]; m.audioOK = true; m.audioText = "rekordbox → DDJ-FLX4"; m.hint = "HPF Echo: " + FX.hpfecho.help
        for (w, h) in [(1280, 800), (1920, 1080), (1000, 640)] {
            for t in Tab.allCases {
                m.tab = t
                let v = ContentView().environmentObject(m).environmentObject(m.updater).frame(width: CGFloat(w), height: CGFloat(h)).preferredColorScheme(.dark)
                let r = ImageRenderer(content: v); r.scale = 1
                if let img = r.nsImage, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
                   let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: "\(dir)/\(t.rawValue)-\(w)x\(h).png"))
                }
            }
        }
    }
}

// MARK: - Constants

let SOUND_NAMES = ["Kick", "Snare", "Clap", "Hi-Hat"]
struct KnobDef { let name: String; let def: Double; let eng: Int? }
let KNOBS = [KnobDef(name: "SOUND", def: 0.375, eng: nil), KnobDef(name: "PITCH", def: 0.5, eng: 1), KnobDef(name: "DRUMS", def: 0.8, eng: 0),
             KnobDef(name: "FILTER", def: 0.5, eng: 6), KnobDef(name: "FX LEVEL", def: 0.6, eng: 4), KnobDef(name: "TIME", def: 0.4, eng: 2),
             KnobDef(name: "FEEDBACK", def: 0.55, eng: 3), KnobDef(name: "SPACE", def: 0.5, eng: 5)]
let KNOB_HELP = [
    "Picks which drum the roll pads play: Kick, Snare, Clap or Hi-Hat.",
    "Makes the drums higher or lower. 0 is normal.",
    "How loud the drum rolls are.",
    "A DJ filter on the whole mix. Turn left for muffled (no highs), right for thin (no bass). Middle is off.",
    "How loud the effects are: echoes, reverb, horn, siren and so on.",
    "How far apart the echo repeats are, in beats. 1/2 is the classic.",
    "How many times the echo repeats before fading. Turn it up for long tails.",
    "How big the reverb sounds. Higher means a bigger room and a longer tail.",
]
let COLORS = ["#9d5cff", "#ff6a1f", "#22d3ee", "#ff4fa3", "#3ddc97", "#ff4d5e", "#facc15", "#f2f2f4"]

// Things a control can do. Stored as numbers: pads 0-7, knobs 100-107, tap 200, sounds 300-303.
enum Target {
    static func name(_ t: Int) -> String {
        switch t {
        case 0..<8: return "Pad \(t + 1)"
        case 100..<108: return "Knob \(t - 99)"
        case 200: return "Tap tempo"
        default: return "Pick \(SOUND_NAMES[t - 300])"
        }
    }
    static func does(_ t: Int, _ m: Model) -> String {
        switch t {
        case 0..<8: return m.padName(t)
        case 100..<108: return KNOBS[t - 100].name.capitalized
        case 200: return "Sets the BPM by hand"
        default: return "Drum sound for rolls"
        }
    }
    static let all = Array(0..<8) + Array(100..<108) + [200, 300, 301, 302, 303]
    static let defaultKeys: [String: Int] = ["a": 0, "s": 1, "d": 2, "f": 3, "z": 4, "x": 5, "c": 6, "v": 7, "t": 200, "q": 300, "w": 301, "e": 302, "r": 303]
}

struct Setup: Codable { var name: String; var slots: [Int]; var knobs: [Double]; var rolls: [Int]? }

enum Tab: String, CaseIterable { case play = "Play", recordings = "Recordings", mapping = "Mapping", settings = "Settings" }

// MARK: - Model

final class Model: ObservableObject {
    @Published var tab = Tab.play
    @Published var bpmText = "···"
    @Published var stateText = "LISTENING"
    @Published var locked = false
    @Published var beat = -1
    @Published var tapMode = false
    @Published var padsOn = [Bool](repeating: false, count: 8)
    @Published var knobs: [Double]
    @Published var slots: [FX]
    @Published var rolls: [FX]
    @Published var hint = ""
    @Published var audioText = "Open rekordbox"
    @Published var audioOK = false
    @Published var audioSilent = false
    @Published var midiDevices: [String] = []
    @Published var midiLog: [String] = []
    @Published var recording = false
    @Published var recNote = ""
    @Published var demoOn = false
    @Published var demoStyle: BeatStyle = .house
    @Published var demoBpm: Double = 124
    @Published var recordings: [URL] = []
    @Published var ownPaths: [String] { didSet { UserDefaults.standard.set(ownPaths, forKey: "own") } } // 4 slots, "" = empty
    @Published var playing: URL? = nil
    @Published var playProgress: Double = 0
    @Published var learnTarget: Int? = nil
    @Published var setups: [Setup] { didSet { UserDefaults.standard.set(try? JSONEncoder().encode(setups), forKey: "setups") } }
    @Published var setupName: String { didSet { UserDefaults.standard.set(setupName, forKey: "setup") } }
    @Published var learnMidi = true
    @Published var midiMap: [String: Int] { didSet { UserDefaults.standard.set(midiMap, forKey: "midimap") } }
    @Published var keyMap: [String: Int] { didSet { UserDefaults.standard.set(keyMap, forKey: "keymap") } }
    @Published var accentHex: String { didSet { UserDefaults.standard.set(accentHex, forKey: "accent") } }
    @Published var volume: Double { didSet { UserDefaults.standard.set(volume, forKey: "volume"); send(Event(kind: .vol, a: volume)) } }
    @Published var snap: Bool { didSet { UserDefaults.standard.set(snap, forKey: "snap"); send(Event(kind: .snap, a: snap ? 1 : 0)) } }
    @Published var oneRoll: Bool { didSet { UserDefaults.standard.set(oneRoll, forKey: "oneRoll"); send(Event(kind: .oneRoll, a: oneRoll ? 1 : 0)) } }
    @Published var metro = false { didSet { pushMetro() } }
    @Published var metroVol: Double { didSet { UserDefaults.standard.set(metroVol, forKey: "metroVol"); pushMetro() } }
    func pushMetro() { send(Event(kind: .metro, a: metro ? 1 : 0, b: metroVol)) }
    @Published var timing: Double { didSet { UserDefaults.standard.set(timing, forKey: "timing"); send(Event(kind: .offset, a: timing)) } }

    let io = AudioIO(), midi = MIDIIn(), demo = DemoPlayer(), updater = Updater(), link = LinkClock()
    @Published var linkPeers = 0
    @Published var useLink: Bool { didSet { UserDefaults.standard.set(useLink, forKey: "useLink"); link.enable(useLink); pushLink() } }
    private(set) var engine: Engine?
    @Published var idleOn = false // no rekordbox, no test beat: pads still play on the Mac's speakers
    private var tempo: Tempo?
    private var held = [Set<String>](repeating: [], count: 8)
    private var timers: [Timer] = [], analysis: DispatchSourceTimer?
    private var lastClock = Date.distantPast, clockOn = false, lastSound = Date()
    private var recFile: AVAudioFile?, recRead = 0

    var accent: Color { Color(hex: accentHex) }
    var sound: Int { min(3, Int(knobs[0] * 4)) }

    // stay fully awake while another app (rekordbox) is in front: no App Nap, so LPD8 presses are never delayed
    private let awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical, .idleSystemSleepDisabled],
                                                              reason: "Live audio effects for rekordbox")
    init() {
        let d = UserDefaults.standard
        knobs = (d.array(forKey: "knobs") as? [Double]) ?? KNOBS.map(\.def)
        let saved = ((d.array(forKey: "slots") as? [Int]) ?? []).compactMap { FX(rawValue: $0) }
        let rmxDefaults: [FX] = [.riser, .delay, .hpfecho, .brake]
        slots = saved.count == 4 ? zip(saved, rmxDefaults).map { FX.rmx.contains($0) ? $0 : $1 } : rmxDefaults // anything not on an RMX-1000 goes back to the default
        let savedRolls = ((d.array(forKey: "rolls") as? [Int]) ?? []).compactMap { FX(rawValue: $0) }
        rolls = savedRolls.count == 4 ? savedRolls.map { $0 == .r32 ? .r16 : $0 } : [.r1, .r2, .r4, .r8]
        midiMap = ((d.dictionary(forKey: "midimap") as? [String: Int]) ?? [:]).filter { $0.key.contains(":") } // drop the old format
        setups = (d.data(forKey: "setups").flatMap { try? JSONDecoder().decode([Setup].self, from: $0) }) ?? []
        setupName = d.string(forKey: "setup") ?? "Main"
        keyMap = (d.dictionary(forKey: "keymap") as? [String: Int]) ?? Target.defaultKeys
        accentHex = d.string(forKey: "accent") ?? COLORS[0]
        volume = d.object(forKey: "volume") as? Double ?? 1
        timing = d.object(forKey: "timing") as? Double ?? 0
        snap = d.object(forKey: "snap") as? Bool ?? true
        oneRoll = d.object(forKey: "oneRoll") as? Bool ?? true
        metroVol = d.object(forKey: "metroVol") as? Double ?? 0.5
        useLink = d.object(forKey: "useLink") as? Bool ?? true
        let op = (d.array(forKey: "own") as? [String]) ?? []; ownPaths = op.count == 4 ? op : ["", "", "", ""]
        io.onEngine = { [weak self] e in DispatchQueue.main.async { self?.attach(e) } }
        midi.onNote = { [weak self] dev, ch, n, on in DispatchQueue.main.async { self?.midiNote(dev, ch, n, on) } }
        midi.onCC = { [weak self] dev, ch, c, v in DispatchQueue.main.async { self?.midiCC(dev, ch, c, v) } }
        midi.onClock = { [weak self] b in DispatchQueue.main.async { self?.lastClock = Date(); self?.clockOn = true; self?.send(Event(kind: .clock, a: b)) } }
        midi.onDevices = { [weak self] names in DispatchQueue.main.async {
            if let old = self?.midiDevices, old != names { self?.releaseAll { !$0.hasPrefix("key-") && $0 != "mouse" } } // a controller came or went: nothing stays stuck on
            self?.midiDevices = names
        } }
        midi.start()
        link.enable(useLink)
        if setups.isEmpty { setups = [Setup(name: "Main", slots: slots.map(\.rawValue), knobs: knobs, rolls: rolls.map(\.rawValue))] }
        timers.append(Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.pollAudio() })
        timers.append(Timer.scheduledTimer(withTimeInterval: 1 / 30, repeats: true) { [weak self] _ in self?.refresh() })
        pollAudio()
        updater.startChecking()
        loadRecordings()
        NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] ev in self?.key(ev) == true ? nil : ev }
        NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.releaseAll { $0.hasPrefix("key-") || $0 == "mouse" } }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in self?.io.stop(); self?.demo.stop() }
    }

    private func attach(_ e: Engine) {
        engine = e
        e.linkClock = link; e.post(Event(kind: .link, a: linked ? 1 : 0))
        let t = Tempo(engine: e); tempo = t
        analysis?.cancel()
        let a = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
        a.schedule(deadline: .now() + 1, repeating: 1); a.setEventHandler { t.analyze() }; a.resume(); analysis = a
        for i in 0..<8 { sendKnob(i) }
        send(Event(kind: .vol, a: volume)); send(Event(kind: .offset, a: timing)); send(Event(kind: .snap, a: snap ? 1 : 0)); send(Event(kind: .oneRoll, a: oneRoll ? 1 : 0)); pushMetro()
        bpmText = "···"; lastSound = Date()
        for i in 0..<8 where !held[i].isEmpty { send(Event(kind: .padOn, id: fx(i).rawValue)) } // keep held pads going on the new sound source
        if recording { recRead = e.recW; send(Event(kind: .rec, a: 1)) } // and keep recording without a glitch
        for k in 0..<4 where !ownPaths[k].isEmpty { if let b = Model.decode(URL(fileURLWithPath: ownPaths[k]), sr: Double(e.sr)) { e.setOwn(k, b) } }
    }
    // linked = Link is on and someone else (rekordbox) is in the session; the test beat keeps its own tempo
    var linked: Bool { useLink && linkPeers > 0 && !demoOn }
    private func pushLink() { send(Event(kind: .link, a: linked ? 1 : 0)) }
    private func pollAudio() {
        let p = link.peers; if p != linkPeers { linkPeers = p; pushLink() }
        guard !demoOn else { return }
        io.poll()
        switch io.state {
        case .running(let dev):
            if idleOn { demo.stop(); idleOn = false }
            audioOK = true; audioText = "rekordbox → \(dev)"
        case .waiting(let s), .failed(let s):
            if !idleOn, let e = try? demo.start(nil) { attach(e); idleOn = true }
            audioOK = false; audioText = s + " (pads play on your Mac)"
        }
    }
    func toggleDemo() {
        defer { pushLink() }
        if demoOn {
            demo.stop(); demoOn = false; engine = nil; pollAudio()
        } else {
            io.stop(); if idleOn { demo.stop(); idleOn = false }
            do { attach(try demo.start(demoStyle)); demo.rate = demoBpm / demoStyle.bpm; demoOn = true; audioOK = true; audioText = "Test beat on your Mac's speakers" }
            catch { audioText = "Couldn't start the test beat"; pollAudio() }
        }
    }
    func setDemoStyle(_ st: BeatStyle) {
        demoStyle = st; demoBpm = st.bpm
        if demoOn { demo.stop(); demoOn = false; toggleDemo() }
    }
    func nudgeDemo(_ d: Double) { setDemoBpm(demoBpm + d) }
    func setDemoBpm(_ b: Double) { demoBpm = min(180, max(70, (b * 10).rounded() / 10)); demo.rate = demoBpm / demoStyle.bpm }
    func setBpm(_ b: Double) {
        if linked { link.setTempo(min(200, max(60, b))); return } // with Link, typing a BPM sets everyone's tempo
        send(Event(kind: .setBpm, a: b)); bpmText = String(format: "%.1f", min(200, max(60, b))) }

    // recordings live in Music/ROLLBOX; the Recordings page lists and plays them
    var recDir: URL { FileManager.default.urls(for: .musicDirectory, in: .userDomainMask)[0].appendingPathComponent("ROLLBOX") }
    private var player: AVAudioPlayer?
    func loadRecordings() {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: recDir, includingPropertiesForKeys: [.creationDateKey])) ?? []
        recordings = files.filter { $0.pathExtension.lowercased() == "wav" }.sorted {
            ((try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast) > ((try? $1.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast)
        }
    }
    func play(_ u: URL) {
        if playing == u { player?.stop(); playing = nil; return }
        player = try? AVAudioPlayer(contentsOf: u); player?.play(); playing = player == nil ? nil : u
    }
    func duration(_ u: URL) -> String {
        guard let f = try? AVAudioFile(forReading: u) else { return "" }
        let s = Int(Double(f.length) / f.fileFormat.sampleRate); return String(format: "%d:%02d", s / 60, s % 60)
    }
    func renameRecording(_ u: URL) {
        let a = NSAlert(); a.messageText = "Rename recording"
        let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24)); f.stringValue = u.deletingPathExtension().lastPathComponent; a.accessoryView = f
        a.addButton(withTitle: "Rename"); a.addButton(withTitle: "Cancel"); a.window.initialFirstResponder = f
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let name = f.stringValue.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "/", with: "-"); guard !name.isEmpty else { return }
        try? FileManager.default.moveItem(at: u, to: u.deletingLastPathComponent().appendingPathComponent(name + ".wav")); loadRecordings()
    }
    func trashRecording(_ u: URL) {
        if playing == u { player?.stop(); playing = nil }
        try? FileManager.default.trashItem(at: u, resultingItemURL: nil); loadRecordings()
    }

    private func refresh() {
        if clockOn && Date().timeIntervalSince(lastClock) > 1 { clockOn = false; send(Event(kind: .clock, a: 0)) }
        guard let e = engine else { return }
        let showing = e.locked || e.tapMode || e.clockBpm > 0 || idleOn || e.linked
        if showing || bpmText != "···" { bpmText = String(format: "%.1f", e.bpm) }
        tapMode = e.tapMode; locked = showing
        stateText = e.linked ? "SYNCED TO REKORDBOX" : idleOn && !e.tapMode ? "NO MUSIC" : e.tapMode ? "SET BY HAND" : e.clockBpm > 0 ? "MIDI CLOCK" : e.locked ? "LOCKED" : "LISTENING"
        let b = e.statBeat, f = b - b.rounded(.down)
        beat = f < 0.4 ? ((Int(b.rounded(.down)) % 4) + 4) % 4 : -1
        if e.pkIn > 0.003 { lastSound = Date() }; e.pkIn = 0
        audioSilent = !demoOn && !idleOn && audioOK && Date().timeIntervalSince(lastSound) > 8
        drainRecording()
        if let p = player, playing != nil { playProgress = p.duration > 0 ? p.currentTime / p.duration : 0; if !p.isPlaying { playing = nil } }
    }
    func send(_ ev: Event) { engine?.post(ev) }

    // pads: 0-3 rolls, 4-7 effect slots
    func fx(_ i: Int) -> FX { i < 4 ? rolls[i] : slots[i - 4] }
    func padName(_ i: Int) -> String { name(fx(i)) }
    func name(_ f: FX) -> String {
        if let k = f.ownSlot, !ownPaths[k].isEmpty { return URL(fileURLWithPath: ownPaths[k]).deletingPathExtension().lastPathComponent }
        return f.name
    }

    // your own sounds: pick an audio file, it goes in a free slot (or the one this pad already uses) and onto the pad
    func loadOwnSound(forPad i: Int) {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.audio]; panel.message = "Pick a sound (MP3, WAV, AIFF, M4A). The first 20 seconds are used."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let slot = fx(i).ownSlot ?? ownPaths.firstIndex(of: "") ?? 0
        guard let e = engine ?? Optional(Engine(sampleRate: 48000)), let buf = Model.decode(url, sr: Double(e.sr)) else {
            NSSound.beep(); return
        }
        engine?.setOwn(slot, buf); ownPaths[slot] = url.path; setPad(i, FX.own[slot])
    }
    static func decode(_ url: URL, sr: Double) -> [Float]? {
        guard let f = try? AVAudioFile(forReading: url) else { return nil }
        let inFmt = f.processingFormat, frames = min(f.length, AVAudioFramePosition(inFmt.sampleRate * 20))
        guard frames > 0, let inBuf = AVAudioPCMBuffer(pcmFormat: inFmt, frameCapacity: AVAudioFrameCount(frames)),
              (try? f.read(into: inBuf, frameCount: AVAudioFrameCount(frames))) != nil,
              let outFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sr, channels: 1, interleaved: false),
              let conv = AVAudioConverter(from: inFmt, to: outFmt),
              let out = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: AVAudioFrameCount(Double(frames) * sr / inFmt.sampleRate) + 4096) else { return nil }
        conv.downmix = true
        var fed = false, err: NSError?
        conv.convert(to: out, error: &err) { _, status in
            if fed { status.pointee = .endOfStream; return nil }
            fed = true; status.pointee = .haveData; return inBuf
        }
        guard err == nil, out.frameLength > 0 else { return nil }
        let x = Array(UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength)))
        let pk = x.map { abs($0) }.max() ?? 1
        return pk > 0 ? x.map { $0 * 0.9 / pk } : x
    }
    func on(_ i: Int, _ src: String) {
        let first = held[i].isEmpty; held[i].insert(src)
        if first { send(Event(kind: .padOn, id: fx(i).rawValue)); padsOn[i] = true; midi.light(note: lpdNote(i), on: true) }
    }
    func off(_ i: Int, _ src: String) {
        guard held[i].remove(src) != nil, held[i].isEmpty else { return }
        send(Event(kind: .padOff, id: fx(i).rawValue)); padsOn[i] = false; midi.light(note: lpdNote(i), on: false)
    }
    // pad i (0-7) gets a new sound: rolls on 1-4, effects on 5-8
    func setPad(_ i: Int, _ f: FX) {
        for src in held[i] { off(i, src) }
        if i < 4 { rolls[i] = f; UserDefaults.standard.set(rolls.map(\.rawValue), forKey: "rolls") }
        else { slots[i - 4] = f; UserDefaults.standard.set(slots.map(\.rawValue), forKey: "slots") }
    }
    // let go of every pad held by a matching source (a key, the mouse, a MIDI controller)
    func releaseAll(_ match: (String) -> Bool) { for i in 0..<8 { for src in held[i] where match(src) { off(i, src) } } }
    func setKnob(_ i: Int, _ v: Double) {
        knobs[i] = min(1, max(0, v)); sendKnob(i)
        UserDefaults.standard.set(knobs, forKey: "knobs")
    }
    private func sendKnob(_ i: Int) {
        if let eng = KNOBS[i].eng { send(Event(kind: .knob, id: eng, a: knobs[i])) } else { send(Event(kind: .drum, id: sound)) }
    }
    func knobText(_ i: Int) -> String {
        let v = knobs[i]
        switch i {
        case 0: return SOUND_NAMES[sound]
        case 1: let st = Int(((v - 0.5) * 24).rounded()); return st > 0 ? "+\(st)" : "\(st)"
        case 3: return v < 0.47 ? "LOW" : v > 0.53 ? "HIGH" : "OFF"
        case 5: return ["1/4", "1/2", "3/4", "1"][min(3, Int(v * 4))]
        default: return "\(Int((v * 100).rounded()))"
        }
    }
    func tap() { send(Event(kind: .tap, a: 0.012)) }
    func pickSound(_ s: Int) { setKnob(0, (Double(s) + 0.5) / 4) }

    // a control fired (from MIDI or keyboard)
    private func fire(_ t: Int, down: Bool, src: String) {
        switch t {
        case 0..<8: down ? on(t, src) : off(t, src)
        case 200: if down { tap() }
        case 300..<304: if down { pickSound(t - 300) }
        default: break
        }
    }

    // MIDI: learned mappings first, then the LPD8 factory layout (notes 36-43, CC 70-77 on mk2 or 1-8 on mk1).
    // Keys remember which controller they came from, so FLX4 and LPD8 mappings never clash.
    private func mk(_ d: Device, _ note: Bool, _ ch: Int, _ num: Int) -> String {
        d == .lpd ? "lpd:\(note ? "n" : "c"):\(num)" : "\(d.rawValue):\(note ? "n" : "c")\(ch):\(num)"
    }
    private func hasLearned(_ d: Device, _ t: Int) -> Bool { midiMap.contains { $0.value == t && $0.key.hasPrefix(d.rawValue + ":") } }
    func lpdNote(_ i: Int) -> Int {
        if let k = midiMap.first(where: { $0.value == i && $0.key.hasPrefix("lpd:n:") })?.key, let n = Int(k.split(separator: ":").last ?? "") { return n }
        return 36 + i
    }
    func midiLabel(_ t: Int) -> String {
        var parts = midiMap.filter { $0.value == t }.keys.sorted().map { k -> String in
            let p = k.split(separator: ":").map(String.init), dev = Device(rawValue: p[0]) ?? .other
            let kind = p[1].hasPrefix("n") ? "Note" : "CC", ch = Int(p[1].dropFirst()).map { " ch \($0 + 1)" } ?? ""
            return "\(dev.label) \(kind) \(p[2])\(dev == .lpd ? "" : ch)"
        }
        if !hasLearned(.lpd, t) {
            if (0..<8).contains(t) { parts.insert("LPD8 Note \(36 + t)", at: 0) }
            if (100..<108).contains(t) { parts.insert("LPD8 CC \(70 + t - 100)", at: 0) }
        }
        return parts.isEmpty ? "Not set" : parts.joined(separator: ", ")
    }
    func keyLabel(_ t: Int) -> String { keyMap.first(where: { $0.value == t }).map { $0.key == " " ? "Space" : $0.key.uppercased() } ?? "Not set" }
    private func log(_ s: String) { midiLog.insert(s, at: 0); if midiLog.count > 8 { midiLog.removeLast() } }

    private func midiNote(_ d: Device, _ ch: Int, _ n: Int, _ isOn: Bool) {
        let key = mk(d, true, ch, n)
        let t = midiMap[key] ?? (d != .ddj && (36...43).contains(n) && !hasLearned(d, n - 36) ? n - 36 : nil)
        if isOn { log("\(d.label) Note \(n)" + (d == .lpd ? "" : " ch \(ch + 1)") + (t.map { " → " + Target.name($0) } ?? "")) }
        if let l = learnTarget, learnMidi, isOn { bindMidi(key, l, d); return }
        if let t { fire(t, down: isOn, src: key) }
    }
    private func midiCC(_ d: Device, _ ch: Int, _ c: Int, _ v: Int) {
        let key = mk(d, false, ch, c)
        let def = d == .ddj ? nil : (70...77).contains(c) ? 100 + c - 70 : (1...8).contains(c) ? 100 + c - 1 : nil
        let t = midiMap[key] ?? (def.flatMap { hasLearned(d, $0) ? nil : $0 })
        log("\(d.label) CC \(c) = \(v)" + (t.map { " → " + Target.name($0) } ?? ""))
        if let l = learnTarget, learnMidi { bindMidi(key, l, d); return }
        guard let t else { return }
        if (100..<108).contains(t) { setKnob(t - 100, Double(v) / 127) } else { fire(t, down: v >= 64, src: key) }
    }
    private func bindMidi(_ key: String, _ t: Int, _ d: Device) {
        var m = midiMap.filter { !($0.value == t && $0.key.hasPrefix(d.rawValue + ":")) }; m[key] = t; midiMap = m; learnTarget = nil
    }
    func learn(_ t: Int, midi: Bool) {
        if learnTarget == t && learnMidi == midi { learnTarget = nil } else { learnTarget = t; learnMidi = midi }
    }

    // saved setups: the effect pads and knob positions
    func loadSetup(_ name: String) {
        guard let st = setups.first(where: { $0.name == name }) else { return }
        for i in 0..<8 { for src in held[i] { off(i, src) } }
        let sl = st.slots.compactMap { FX(rawValue: $0) }; if sl.count == 4 { slots = sl; UserDefaults.standard.set(st.slots, forKey: "slots") }
        let rl = (st.rolls ?? []).compactMap { FX(rawValue: $0) }; if rl.count == 4 { rolls = rl; UserDefaults.standard.set(st.rolls, forKey: "rolls") }
        if st.knobs.count == 8 { for i in 0..<8 { setKnob(i, st.knobs[i]) } }
        setupName = name
    }
    func saveSetup() {
        let cur = Setup(name: setupName, slots: slots.map(\.rawValue), knobs: knobs, rolls: rolls.map(\.rawValue))
        if let i = setups.firstIndex(where: { $0.name == setupName }) { setups[i] = cur } else { setups.append(cur) }
    }
    func saveSetupAs() {
        let a = NSAlert(); a.messageText = "Name this setup"; a.informativeText = "It saves your effect pads and knob positions."
        let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24)); f.placeholderString = "e.g. House night"; a.accessoryView = f
        a.addButton(withTitle: "Save"); a.addButton(withTitle: "Cancel"); a.window.initialFirstResponder = f
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let name = f.stringValue.trimmingCharacters(in: .whitespaces); guard !name.isEmpty else { return }
        setupName = name; saveSetup()
    }
    func deleteSetup() {
        guard setups.count > 1 else { return }
        setups.removeAll { $0.name == setupName }; loadSetup(setups[0].name)
    }
    func clearMapping(_ t: Int) { midiMap = midiMap.filter { $0.value != t }; keyMap = keyMap.filter { $0.value != t } }
    func resetMappings() { midiMap = [:]; keyMap = Target.defaultKeys }
    var flxPads: Bool { midiDevices.contains { Device.of($0) == .ddj } }

    // keyboard
    private func key(_ ev: NSEvent) -> Bool {
        guard !ev.modifierFlags.contains(.command), let ch = ev.charactersIgnoringModifiers?.lowercased(), !ch.isEmpty else { return false }
        if let l = learnTarget {
            if ev.keyCode == 53 { if ev.type == .keyDown { learnTarget = nil }; return true } // Esc cancels
            if !learnMidi {
                if ev.type == .keyDown { var m = keyMap.filter { $0.value != l }; m[ch] = l; keyMap = m; learnTarget = nil }
                return true
            }
        }
        guard let t = keyMap[ch] else { return false }
        if ev.type == .keyDown && ev.isARepeat { return true }
        fire(t, down: ev.type == .keyDown, src: "key-\(ch)")
        return true
    }

    // recording to Music/ROLLBOX
    func toggleRec() {
        guard let e = engine else { return }
        if recording {
            send(Event(kind: .rec, a: 0)); drainRecording(); recFile = nil; recording = false; recNote = "Saved. Find it on the Recordings page."; loadRecordings()
            return
        }
        let dir = recDir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fmt = DateFormatter(); fmt.dateFormat = "yyyy-MM-dd HH-mm"
        let url = dir.appendingPathComponent("ROLLBOX \(fmt.string(from: Date())).wav")
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: Double(e.sr), AVNumberOfChannelsKey: 2,
                                       AVLinearPCMBitDepthKey: 24, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
        recFile = try? AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard recFile != nil else { recNote = "Could not create the recording"; return }
        recRead = e.recW; send(Event(kind: .rec, a: 1)); recording = true; recNote = ""
    }
    private func drainRecording() {
        guard let e = engine, let file = recFile else { return }
        let w = e.recW, cap = e.recCap
        var count = w - recRead; if count < 0 { count += cap }
        guard count > 0, let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(count)) else { return }
        let l = buf.floatChannelData![0], r = buf.floatChannelData![1]
        for i in 0..<count { let j = (recRead + i) % cap; l[i] = e.recL[j]; r[i] = e.recR[j] }
        buf.frameLength = AVAudioFrameCount(count); try? file.write(from: buf); recRead = w
    }
}

// MARK: - Shell

let BG = Color(hex: "#0b0a10"), CARD = Color(hex: "#14121b"), CARD2 = Color(hex: "#1c1925"), LINE = Color(hex: "#2a2635"), OK = Color(hex: "#3ddc97"), BAD = Color(hex: "#ff4d5e")
let DIM = Color.white.opacity(0.5), FAINT = Color.white.opacity(0.3)
let PERMISSION_URL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture")!
let CANVAS = CGSize(width: 1280, height: 800)

// Everything is laid out on a fixed 1280x800 canvas, then scaled to fit the window,
// so it looks the same in a small window and in full screen.
struct ContentView: View {
    @EnvironmentObject var m: Model
    @EnvironmentObject var u: Updater
    var body: some View {
        GeometryReader { g in
            let sc = min(g.size.width / CANVAS.width, g.size.height / CANVAS.height)
            Page().frame(width: CANVAS.width, height: CANVAS.height)
                .scaleEffect(sc).frame(width: g.size.width, height: g.size.height)
        }
        .background(BG.ignoresSafeArea())
        .tint(m.accent)
    }
}

struct Page: View {
    @EnvironmentObject var m: Model
    @EnvironmentObject var u: Updater
    var body: some View {
        VStack(spacing: 0) {
            if u.available != nil { UpdateBar() }
            TopBar().padding(.horizontal, 40).frame(height: 76)
            Group {
                switch m.tab {
                case .play: PlayPage()
                case .recordings: RecordingsPage()
                case .mapping: MappingPage()
                case .settings: SettingsPage()
                }
            }
            .padding(.horizontal, 40).padding(.bottom, 32)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }
}

// a rounded panel with a title and an optional ? button
struct Card<Content: View>: View {
    let title: String; let help: String?; let content: Content
    init(_ title: String, help: String? = nil, @ViewBuilder content: () -> Content) { self.title = title; self.help = help; self.content = content() }
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 8) {
                Text(title).font(.system(size: 12, weight: .semibold)).tracking(1.8).foregroundStyle(DIM)
                if let help { HelpDot(help) }
            }
            content
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 24).fill(CARD))
        .overlay(RoundedRectangle(cornerRadius: 24).stroke(LINE))
    }
}

// the ? button: click for an explanation, hover to show it in the help line
struct HelpDot: View {
    @EnvironmentObject var m: Model
    let text: String
    @State private var open = false
    init(_ t: String) { text = t }
    var body: some View {
        Button { open.toggle() } label: {
            Text("?").font(.system(size: 11, weight: .bold)).foregroundStyle(DIM)
                .frame(width: 18, height: 18).background(Circle().fill(CARD2)).overlay(Circle().stroke(LINE))
        }
        .buttonStyle(.plain)
        .popover(isPresented: $open, arrowEdge: .bottom) {
            Text(text).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true).frame(width: 260, alignment: .leading).padding(16)
        }
        .onHover { if $0 { m.hint = text } }
    }
}
extension View {
    func explains(_ text: String, _ m: Model) -> some View { onHover { if $0 { m.hint = text } } }
}

struct UpdateBar: View {
    @EnvironmentObject var u: Updater
    @EnvironmentObject var m: Model
    var body: some View {
        HStack(spacing: 14) {
            Text(u.busy ? u.status : "A new version of ROLLBOX is ready.").font(.system(size: 13, weight: .medium))
            if !u.busy { Pill("Update now", fill: m.accent, text: Color(hex: m.accentHex).isLight ? .black : .white) { u.install() } }
        }
        .frame(maxWidth: .infinity).frame(height: 48).background(m.accent.opacity(0.18))
    }
}

struct TopBar: View {
    @EnvironmentObject var m: Model
    var body: some View {
        HStack(spacing: 32) {
            HStack(spacing: 12) {
                Logo(size: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text("ROLLBOX").font(.system(size: 15, weight: .bold)).tracking(4).foregroundStyle(.white)
                    Text("by JKEN").font(.system(size: 10, weight: .semibold)).tracking(2).foregroundStyle(DIM)
                }
            }
            HStack(spacing: 6) {
                ForEach(Tab.allCases, id: \.self) { t in
                    Button { m.tab = t } label: {
                        Text(t.rawValue).font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(m.tab == t ? Color.white : DIM)
                            .padding(.horizontal, 18).frame(height: 36)
                            .background(Capsule().fill(m.tab == t ? CARD2 : Color.clear))
                            .overlay(Capsule().stroke(m.tab == t ? LINE : Color.clear))
                    }.buttonStyle(.plain)
                }
            }
            Spacer()
            Menu {
                ForEach(m.setups, id: \.name) { st in
                    Button { m.loadSetup(st.name) } label: { Text(st.name == m.setupName ? "✓ " + st.name : "    " + st.name) }
                }
                Divider()
                Button("Save changes to “\(m.setupName)”") { m.saveSetup() }
                Button("Save as new setup…") { m.saveSetupAs() }
                if m.setups.count > 1 { Button("Delete “\(m.setupName)”") { m.deleteSetup() } }
            } label: {
                Text("Setup: \(m.setupName)").font(.system(size: 13, weight: .semibold))
            }
            .menuStyle(.borderlessButton).fixedSize().padding(.horizontal, 16).frame(height: 36)
            .background(Capsule().fill(CARD2)).overlay(Capsule().stroke(LINE))
            .explains("Setups save your pad choices and knob positions, so you can switch between them, e.g. one for house and one for hip-hop.", m)
            Pill(m.recording ? "● Recording" : "Record", fill: m.recording ? BAD : nil) { m.toggleRec() }
                .explains("Records everything you hear, effects included, to Music › ROLLBOX.", m)
        }
    }
}

// the app icon, drawn live so it follows the chosen color
struct Logo: View {
    @EnvironmentObject var m: Model
    let size: CGFloat
    var body: some View {
        let pad = size * 0.27, gap = size * 0.07
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.24).fill(LinearGradient(colors: [Color(hex: "#221838"), Color(hex: "#0e0c16")], startPoint: .top, endPoint: .bottom))
                .overlay(RoundedRectangle(cornerRadius: size * 0.24).stroke(m.accent.opacity(0.45), lineWidth: 1))
            VStack(spacing: gap) {
                HStack(spacing: gap) { cell(false); cell(true) }
                HStack(spacing: gap) { cell(false); cell(false) }
            }
        }.frame(width: size, height: size)
        .shadow(color: m.accent.opacity(0.35), radius: 6)
    }
    func cell(_ lit: Bool) -> some View {
        RoundedRectangle(cornerRadius: size * 0.06)
            .fill(lit ? AnyShapeStyle(LinearGradient(colors: [m.accent.mix(.white, 0.3), m.accent.mix(.black, 0.1)], startPoint: .top, endPoint: .bottom)) : AnyShapeStyle(Color(hex: "#2e2642")))
            .frame(width: size * 0.27, height: size * 0.27)
    }
}

// a number you can click to type a new BPM; Enter sets it, Esc cancels
struct BpmField: View {
    let text: String, size: CGFloat, width: CGFloat, onSet: (Double) -> Void
    @State private var editing = false
    @State private var draft = ""
    @FocusState private var focused: Bool
    var body: some View {
        Group {
            if editing {
                TextField("", text: $draft)
                    .textFieldStyle(.plain).focused($focused)
                    .onSubmit { if let v = Double(draft.replacingOccurrences(of: ",", with: ".")) { onSet(v) }; editing = false }
                    .onExitCommand { editing = false }
                    .onChange(of: focused) { _, f in if !f { editing = false } }
                    .padding(.horizontal, 4)
                    .background(RoundedRectangle(cornerRadius: size * 0.15).stroke(Color.white.opacity(0.35)))
            } else {
                Text(text).foregroundStyle(text == "···" ? FAINT : .white).lineLimit(1).minimumScaleFactor(0.5) // shrink, never cut off
                    .onTapGesture { draft = text == "···" ? "" : text; editing = true; DispatchQueue.main.async { focused = true } }
                    .help("Click to type a BPM")
            }
        }
        .font(.system(size: size, weight: .semibold, design: .rounded)).monospacedDigit().foregroundStyle(.white)
        .frame(width: width, alignment: size > 20 ? .leading : .center)
    }
}

struct Pill: View {
    let title: String, fill: Color?, text: Color, height: CGFloat, action: () -> Void
    init(_ t: String, fill: Color? = nil, text: Color = .white, height: CGFloat = 36, action: @escaping () -> Void) { title = t; self.fill = fill; self.text = text; self.height = height; self.action = action }
    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: 13, weight: .semibold)).lineLimit(1).fixedSize().foregroundStyle(text).padding(.horizontal, 18).frame(height: height)
                .background(Capsule().fill(fill ?? CARD2)).overlay(Capsule().stroke(LINE))
        }.buttonStyle(.plain)
    }
}

// MARK: - Play

struct PlayPage: View {
    @EnvironmentObject var m: Model
    var body: some View {
        VStack(spacing: 24) {
            HStack(spacing: 24) {
                TempoCard().frame(width: 400)
                DrumCard().frame(width: 380)
                ConnectionsCard()
            }.frame(height: 170)
            HStack(spacing: 24) {
                PadsCard()
                KnobsCard().frame(width: 390)
            }
            HintBar()
        }
    }
}

struct TempoCard: View {
    @EnvironmentObject var m: Model
    var body: some View {
        Card("TEMPO", help: "With Link on (Settings), ROLLBOX uses rekordbox's own beat grid, so rolls land exactly on the beats you see in rekordbox. Otherwise it listens to rekordbox and finds the BPM by itself. LOCKED means it is sure, and your rolls will land on the beat. If the number is wrong: click it and type the right BPM, TAP along to the beat, or press ÷2 or ×2. AUTO goes back to automatic.") {
            HStack(alignment: .center, spacing: 18) {
                BpmField(text: m.bpmText, size: 48, width: 140) { m.setBpm($0) }
                    .explains("Click the BPM to type it in yourself (60 to 200). Press AUTO to go back to finding it automatically.", m)
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 8) {
                        Circle().fill(m.locked ? OK : Color.orange).frame(width: 8, height: 8)
                        Text(m.stateText).font(.system(size: 12, weight: .semibold)).tracking(1.5).foregroundStyle(m.locked ? OK : DIM)
                    }
                    HStack(spacing: 8) {
                        ForEach(0..<4, id: \.self) { i in RoundedRectangle(cornerRadius: 3).fill(i == m.beat ? m.accent : Color.white.opacity(0.12)).frame(width: 22, height: 8) }
                        Button { m.metro.toggle() } label: {
                            Image(systemName: "metronome.fill").font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(m.metro ? (Color(hex: m.accentHex).isLight ? Color.black : Color.white) : DIM)
                                .frame(width: 30, height: 22).background(Capsule().fill(m.metro ? m.accent : CARD2)).overlay(Capsule().stroke(LINE))
                        }.buttonStyle(.plain).padding(.leading, 4)
                        .explains("Metronome: a click on every beat (higher on beat 1). During a set it plays only in your headphones, never on the speakers.", m)
                    }
                    HStack(spacing: 6) {
                        Pill("TAP", height: 30) { m.tap() }.explains("Tap along to the beat 4 times to set the BPM by hand.", m)
                        Pill("÷2", height: 30) { m.send(Event(kind: .scale, a: 0.5)) }.explains("Halves the BPM, if it reads double.", m)
                        Pill("×2", height: 30) { m.send(Event(kind: .scale, a: 2)) }.explains("Doubles the BPM, if it reads half.", m)
                        if m.tapMode { Pill("AUTO", height: 30) { m.send(Event(kind: .auto)) }.explains("Go back to finding the BPM by itself.", m) }
                    }
                }
            }
        }
    }
}

struct DrumCard: View {
    @EnvironmentObject var m: Model
    let icons = ["circle.fill", "circle.circle", "hands.clap.fill", "circle.dotted"]
    var body: some View {
        Card("DRUM SOUND", help: "Picks which drum the roll pads play. Also on knob K1, or the Q W E R keys.") {
            HStack(spacing: 10) {
                ForEach(0..<4, id: \.self) { s in
                    let sel = m.sound == s
                    Button { m.pickSound(s) } label: {
                        VStack(spacing: 6) {
                            Image(systemName: icons[s]).font(.system(size: 18))
                            Text(SOUND_NAMES[s]).font(.system(size: 13, weight: .semibold))
                            Text(m.keyLabel(300 + s)).font(.system(size: 10, weight: .bold, design: .monospaced))
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(RoundedRectangle(cornerRadius: 4).stroke(sel ? Color.white.opacity(0.6) : LINE))
                                .opacity(m.keyLabel(300 + s) == "Not set" ? 0 : 0.8)
                        }
                        .foregroundStyle(sel ? (Color(hex: m.accentHex).isLight ? Color.black : Color.white) : DIM)
                        .frame(maxWidth: .infinity).frame(height: 86)
                        .background(RoundedRectangle(cornerRadius: 14).fill(sel ? m.accent : CARD2))
                        .overlay(RoundedRectangle(cornerRadius: 14).stroke(sel ? m.accent : LINE))
                    }.buttonStyle(.plain)
                    .explains("Roll pads will play the \(SOUND_NAMES[s].lowercased()). Shortcut: the \(m.keyLabel(300 + s)) key.", m)
                }
            }
        }
    }
}

struct ConnectionsCard: View {
    @EnvironmentObject var m: Model
    var body: some View {
        let lpd = m.midiDevices.first { Device.of($0) == .lpd }
        Card("CONNECTIONS", help: "Green means it's working. Without rekordbox the pads still play through your Mac's speakers, at 120 BPM or whatever BPM you type in. No controller? Click the pads or use the keyboard. Test beat plays a built-in loop so you can try the effects too.") {
            VStack(alignment: .leading, spacing: 10) {
                Status(ok: !m.midiDevices.isEmpty, text: lpd != nil ? "LPD8 connected" : m.midiDevices.first ?? "No controller (mouse and keys work)")
                HStack(spacing: 8) {
                    Status(ok: m.audioOK && !m.audioSilent, text: m.audioSilent ? "No sound from rekordbox" : m.audioText)
                    if m.audioSilent { Button("Fix") { NSWorkspace.shared.open(PERMISSION_URL) }.buttonStyle(.link).font(.system(size: 13)) }
                }
                HStack(spacing: 6) {
                    Pill(m.demoOn ? "■  Stop" : "▶  Test beat", fill: m.demoOn ? m.accent.opacity(0.35) : nil, height: 32) { m.toggleDemo() }
                        .explains("Plays a built-in beat through your Mac's speakers so you can try every pad and knob without rekordbox.", m)
                    Menu {
                        ForEach(BeatStyle.allCases, id: \.self) { st in Button("\(st.rawValue)  (\(Int(st.bpm)) BPM)") { m.setDemoStyle(st) } }
                    } label: { Text(m.demoStyle.rawValue).font(.system(size: 13, weight: .semibold)) }
                    .menuStyle(.borderlessButton).fixedSize().padding(.horizontal, 14).frame(height: 32)
                    .background(Capsule().fill(CARD2)).overlay(Capsule().stroke(LINE))
                    .explains("Pick the style of test beat: House, Tech House, Hip-Hop or EDM.", m)
                    HStack(spacing: 0) {
                        Button { m.nudgeDemo(-1) } label: { Text("−").frame(width: 28, height: 32) }.buttonStyle(.plain)
                        BpmField(text: String(format: m.demoBpm.truncatingRemainder(dividingBy: 1) == 0 ? "%.0f" : "%.1f", m.demoBpm), size: 13, width: 40) { m.setDemoBpm($0) }
                        Button { m.nudgeDemo(1) } label: { Text("+").frame(width: 28, height: 32) }.buttonStyle(.plain)
                    }
                    .font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                    .background(Capsule().fill(CARD2)).overlay(Capsule().stroke(LINE))
                    .explains("Speeds the test beat up or slows it down, like a pitch fader. Click the number to type a BPM. Watch ROLLBOX re-lock to it.", m)
                }
            }
        }
    }
}

struct PadsCard: View {
    @EnvironmentObject var m: Model
    var body: some View {
        Card("PADS", help: "Hold a pad to play it, let go to stop. Top row: effects. Bottom row: drum rolls using the drum sound you picked. Click ⌄ on any pad to change what it does. Pads match the LPD8: 5 to 8 on top, 1 to 4 below.") {
            VStack(alignment: .leading, spacing: 12) {
                RowLabel("EFFECTS", "build up, break down, release")
                HStack(spacing: 16) { ForEach(4..<8, id: \.self) { PadView(i: $0) } }
                HStack {
                    RowLabel("DRUM ROLLS", "hold to play")
                    Spacer()
                    Toggle(isOn: $m.snap) { Text("Snap to beat").font(.system(size: 12, weight: .semibold)).foregroundStyle(.white.opacity(0.8)) }
                        .toggleStyle(.switch).controlSize(.small)
                        .explains("Snap to beat ON: a roll waits for the next beat before it starts, so it is always in time. OFF: it starts the instant you hit the pad.", m)
                    HelpDot("Snap to beat ON: when you hit a roll pad, the roll waits for the next beat, so it always starts in time (like the RMX-1000). OFF: it starts the moment you hit the pad.")
                    Toggle(isOn: $m.oneRoll) { Text("One roll at a time").font(.system(size: 12, weight: .semibold)).foregroundStyle(.white.opacity(0.8)) }
                        .toggleStyle(.switch).controlSize(.small).padding(.leading, 10)
                        .explains("One roll at a time ON: hitting another roll pad while one is playing switches speed smoothly, in time, with no doubled-up hits. Let go and it goes back to the pad you are still holding.", m)
                    HelpDot("ON: pressing a second roll pad takes over from the first one right where it is, in time, with no overlapping drum hits. Let go of it and the first roll carries on. OFF: each pad press starts its roll fresh.")
                }.padding(.top, 10)
                HStack(spacing: 16) { ForEach(0..<4, id: \.self) { PadView(i: $0) } }
            }
        }
    }
}
struct RowLabel: View {
    let a: String, b: String
    init(_ a: String, _ b: String) { self.a = a; self.b = b }
    var body: some View {
        HStack(spacing: 8) {
            Text(a).font(.system(size: 11, weight: .semibold)).tracking(1.5).foregroundStyle(DIM)
            Text(b).font(.system(size: 11)).foregroundStyle(FAINT)
        }
    }
}

struct PadView: View {
    @EnvironmentObject var m: Model
    let i: Int
    @State private var pressed = false
    var body: some View {
        let on = m.padsOn[i], f = m.fx(i), txt = Color(hex: m.accentHex).isLight ? Color.black : Color.white
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Image(systemName: f.icon).font(.system(size: 17, weight: .semibold)).foregroundStyle(on ? txt : m.accent)
                Spacer()
                Text("\(i + 1) · \(m.keyLabel(i))").font(.system(size: 11, weight: .semibold)).opacity(on ? 0.7 : 0.35)
                Menu {
                    if i < 4 {
                        ForEach(FX.rollChoices, id: \.self) { c in Button(c.name) { m.setPad(i, c) } }
                    } else {
                        ForEach(FX.groups, id: \.0) { g in Section(g.0) { ForEach(g.1, id: \.self) { c in Button(c.name) { m.setPad(i, c) } } } }
                    }
                } label: { Image(systemName: "chevron.down").font(.system(size: 11, weight: .bold)) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().padding(.leading, 4)
            }
            Spacer()
            Text(m.padName(i)).font(.system(size: 16, weight: .semibold)).lineLimit(1)
        }
        .foregroundStyle(on ? txt : .white)
        .padding(16)
        .frame(maxWidth: .infinity).frame(height: 124)
        .background(
            RoundedRectangle(cornerRadius: 18)
                .fill(on ? AnyShapeStyle(LinearGradient(colors: [m.accent.mix(.white, 0.2), m.accent.mix(.black, 0.15)], startPoint: .topLeading, endPoint: .bottomTrailing))
                         : AnyShapeStyle(CARD2))
        )
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(on ? m.accent.mix(.white, 0.35) : LINE))
        .shadow(color: on ? m.accent.opacity(0.5) : .clear, radius: 18)
        .scaleEffect(on ? 0.97 : 1).animation(.easeOut(duration: 0.06), value: on)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { _ in if !pressed { pressed = true; m.on(i, "mouse") } }
            .onEnded { _ in pressed = false; m.off(i, "mouse") })
        .explains("\(m.padName(i)): \(f.help)", m)
    }
}

struct KnobsCard: View {
    @EnvironmentObject var m: Model
    var body: some View {
        Card("KNOBS", help: "These match the 8 knobs on the LPD8 (K1 to K4 on top). Drag a knob up or down with the mouse, double-click to reset it. Hover any knob to see what it does.") {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), spacing: 22) {
                ForEach(0..<8, id: \.self) { KnobView(i: $0) }
            }
        }
    }
}

struct KnobView: View {
    @EnvironmentObject var m: Model
    let i: Int
    @State private var start: Double? = nil
    var body: some View {
        let v = m.knobs[i]
        VStack(spacing: 10) {
            ZStack {
                Circle().trim(from: 0, to: 0.75).stroke(Color.white.opacity(0.1), style: StrokeStyle(lineWidth: 6, lineCap: .round)).rotationEffect(.degrees(135))
                Circle().trim(from: 0, to: 0.75 * v).stroke(m.accent, style: StrokeStyle(lineWidth: 6, lineCap: .round)).rotationEffect(.degrees(135))
                Text(m.knobText(i)).font(.system(size: 12, weight: .semibold)).monospacedDigit().foregroundStyle(.white)
            }
            .frame(width: 56, height: 56)
            .contentShape(Circle())
            // drag needs a little movement, so a double-click gets through to reset
            .gesture(DragGesture(minimumDistance: 2)
                .onChanged { g in if start == nil { start = v }; m.setKnob(i, start! - g.translation.height / 180) }
                .onEnded { _ in start = nil })
            HStack(spacing: 5) {
                Text(KNOBS[i].name).font(.system(size: 10, weight: .semibold)).tracking(0.8).foregroundStyle(DIM).lineLimit(1).fixedSize()
                HelpDot(KNOB_HELP[i]).scaleEffect(0.85)
            }
            Text("K\(i + 1)").font(.system(size: 10, weight: .medium)).foregroundStyle(FAINT)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { m.setKnob(i, KNOBS[i].def) }
        .explains("K\(i + 1) \(KNOBS[i].name.capitalized): \(KNOB_HELP[i]) Double-click to reset.", m)
    }
}

struct HintBar: View {
    @EnvironmentObject var m: Model
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "info.circle").foregroundStyle(m.accent)
            Text(m.hint.isEmpty ? "Point at anything to see what it does. Hold a pad to play it." : m.hint)
                .foregroundStyle(.white.opacity(0.75)).lineLimit(1)
            Spacer()
            if !m.recNote.isEmpty { Text(m.recNote).foregroundStyle(DIM) }
        }
        .font(.system(size: 13))
        .padding(.horizontal, 20).frame(height: 44)
        .background(RoundedRectangle(cornerRadius: 14).fill(CARD))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(LINE))
    }
}

struct Status: View {
    let ok: Bool, text: String
    var body: some View {
        HStack(spacing: 10) { Circle().fill(ok ? OK : BAD).frame(width: 8, height: 8); Text(text).font(.system(size: 13)).foregroundStyle(.white.opacity(0.75)).lineLimit(1) }
    }
}

// MARK: - Recordings

struct RecordingsPage: View {
    @EnvironmentObject var m: Model
    var body: some View {
        Card("RECORDINGS", help: "Everything you record with the Record button, effects included. Saved as WAV files in your Music folder, inside ROLLBOX.") {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(m.recordings.isEmpty ? "" : "\(m.recordings.count) recording\(m.recordings.count == 1 ? "" : "s")").font(.system(size: 13)).foregroundStyle(DIM)
                    Spacer()
                    Pill(m.recording ? "● Stop recording" : "● Record", fill: m.recording ? BAD : nil, height: 32) { m.toggleRec() }
                    Pill("Open folder", height: 32) { try? FileManager.default.createDirectory(at: m.recDir, withIntermediateDirectories: true); NSWorkspace.shared.open(m.recDir) }
                }
                if m.recordings.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "waveform").font(.system(size: 34)).foregroundStyle(m.accent)
                        Text("No recordings yet").font(.system(size: 16, weight: .semibold)).foregroundStyle(.white)
                        Text("Press Record, play your set, then press it again. It shows up here.").font(.system(size: 13)).foregroundStyle(DIM)
                    }.frame(maxWidth: .infinity).padding(.top, 120)
                } else {
                    ScrollView {
                        VStack(spacing: 8) { ForEach(m.recordings, id: \.self) { RecRow(u: $0) } }
                    }
                }
            }
        }
        .onAppear { m.loadRecordings() }
    }
}

struct RecRow: View {
    @EnvironmentObject var m: Model
    let u: URL
    var body: some View {
        let on = m.playing == u
        HStack(spacing: 16) {
            Button { m.play(u) } label: {
                Image(systemName: on ? "stop.fill" : "play.fill").font(.system(size: 13)).foregroundStyle(on ? Color.white : m.accent)
                    .frame(width: 36, height: 36).background(Circle().fill(on ? m.accent : CARD))
            }.buttonStyle(.plain)
            VStack(alignment: .leading, spacing: 6) {
                Text(u.deletingPathExtension().lastPathComponent).font(.system(size: 14, weight: .semibold)).foregroundStyle(.white).lineLimit(1)
                if on {
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.white.opacity(0.1))
                            Capsule().fill(m.accent).frame(width: g.size.width * m.playProgress)
                        }
                    }.frame(height: 4)
                } else {
                    Text(m.duration(u)).font(.system(size: 12)).foregroundStyle(DIM)
                }
            }
            Spacer()
            Pill("Show in Finder", height: 30) { NSWorkspace.shared.activateFileViewerSelecting([u]) }
            Pill("Rename", height: 30) { m.renameRecording(u) }
            Button { m.trashRecording(u) } label: { Image(systemName: "trash").foregroundStyle(DIM).frame(width: 30, height: 30) }.buttonStyle(.plain).help("Move to Trash")
        }
        .padding(.horizontal, 16).frame(height: 64)
        .background(RoundedRectangle(cornerRadius: 14).fill(CARD2.opacity(0.7)))
    }
}

// MARK: - Mapping

struct MappingPage: View {
    @EnvironmentObject var m: Model
    var body: some View {
        HStack(alignment: .top, spacing: 24) {
            Card("WHICH BUTTON DOES WHAT", help: "To change a control: click its box under Controller or Keyboard, then hit the pad, turn the knob or press the key you want. Esc cancels. ✕ clears it.") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Click a box, then hit a pad, turn a knob or press a key.").font(.system(size: 13)).foregroundStyle(DIM)
                        Spacer()
                        Pill("Reset to LPD8 defaults", height: 30) { m.resetMappings() }
                    }
                    HStack(spacing: 0) { col("CONTROL", 120); col("WHAT IT DOES", 170); col("CONTROLLER", 230); col("KEYBOARD", 110) }.padding(.horizontal, 16).padding(.top, 8)
                    ScrollView {
                        VStack(spacing: 8) { ForEach(Target.all, id: \.self) { MapRow(t: $0) } }
                    }
                }
            }
            .frame(width: 760)
            Card("TEST YOUR CONTROLLER", help: "Shows every message your controller sends. If you hit a pad and nothing shows up here, the controller isn't connected.") {
                VStack(alignment: .leading, spacing: 16) {
                    Text(m.midiDevices.isEmpty ? "No MIDI controller plugged in. The mouse and keyboard still work, and Test beat on the Play page lets you hear everything." : "Connected: " + m.midiDevices.joined(separator: ", "))
                        .font(.system(size: 13)).foregroundStyle(.white.opacity(0.65)).fixedSize(horizontal: false, vertical: true)
                    if m.flxPads {
                        Text("To play ROLLBOX from the FLX4's pads: in rekordbox, put a deck's pads in SAMPLER mode with empty slots. Then click a Controller box on the left and hit the FLX4 pad.")
                            .font(.system(size: 13)).foregroundStyle(.white.opacity(0.8)).fixedSize(horizontal: false, vertical: true)
                            .padding(14).background(RoundedRectangle(cornerRadius: 12).fill(m.accent.opacity(0.15)))
                    }
                    RowLabel("INCOMING", "live")
                    VStack(alignment: .leading, spacing: 8) {
                        if m.midiLog.isEmpty { Text("Hit a pad or turn a knob…").font(.system(size: 13)).foregroundStyle(FAINT) }
                        ForEach(Array(m.midiLog.enumerated()), id: \.offset) { i, s in
                            Text(s).font(.system(size: 13, design: .monospaced)).foregroundStyle(i == 0 ? m.accent : .white.opacity(0.55)).lineLimit(1)
                        }
                    }
                }
            }
        }
    }
    func col(_ s: String, _ w: CGFloat) -> some View { Text(s).font(.system(size: 11, weight: .semibold)).tracking(1.5).foregroundStyle(DIM).frame(width: w, alignment: .leading) }
}

struct MapRow: View {
    @EnvironmentObject var m: Model
    let t: Int
    var body: some View {
        HStack(spacing: 0) {
            Text(Target.name(t)).font(.system(size: 13, weight: .semibold)).frame(width: 120, alignment: .leading)
            Text(Target.does(t, m)).font(.system(size: 13)).foregroundStyle(DIM).lineLimit(1).frame(width: 170, alignment: .leading)
            cell(midi: true).frame(width: 230, alignment: .leading)
            cell(midi: false).frame(width: 110, alignment: .leading).opacity((100..<108).contains(t) ? 0 : 1)
            Spacer()
            Button { m.clearMapping(t) } label: { Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundStyle(FAINT) }
                .buttonStyle(.plain).help("Clear")
        }
        .padding(.horizontal, 16).frame(height: 44)
        .background(RoundedRectangle(cornerRadius: 12).fill(CARD2.opacity(0.7)))
    }
    func cell(midi: Bool) -> some View {
        let active = m.learnTarget == t && m.learnMidi == midi
        let label = active ? (midi ? "Hit a control…" : "Press a key…") : midi ? m.midiLabel(t) : m.keyLabel(t)
        return Button { m.learn(t, midi: midi) } label: {
            Text(label).font(.system(size: 12, weight: .semibold)).lineLimit(1).truncationMode(.tail).padding(.horizontal, 12).frame(height: 28)
                .frame(maxWidth: midi ? 214 : 96, alignment: .leading)
                .foregroundStyle(active ? Color.white : label == "Not set" ? FAINT : Color.white)
                .background(Capsule().fill(active ? m.accent.opacity(0.35) : BG))
                .overlay(Capsule().stroke(active ? m.accent : LINE))
        }.buttonStyle(.plain)
    }
}

// MARK: - Settings

struct SettingsPage: View {
    @EnvironmentObject var m: Model
    @EnvironmentObject var u: Updater
    var body: some View {
        HStack(alignment: .top, spacing: 24) {
            VStack(spacing: 24) {
                Card("LOOK") {
                    row("Color") {
                        HStack(spacing: 12) {
                            ForEach(COLORS, id: \.self) { c in
                                Circle().fill(Color(hex: c)).frame(width: 28, height: 28)
                                    .overlay(Circle().stroke(Color.white, lineWidth: m.accentHex == c ? 2 : 0).padding(-4))
                                    .onTapGesture { m.accentHex = c }
                            }
                            ColorPicker("", selection: Binding(get: { m.accent }, set: { m.accentHex = $0.hex }), supportsOpacity: false).labelsHidden()
                        }
                    }
                }.frame(height: 150)
                Card("UPDATES", help: "ROLLBOX checks for new versions by itself. When one is ready, a bar appears at the top of the window: one click installs it.") {
                    row("Version") { Text(u.versionText).monospacedDigit().foregroundStyle(.white) }
                    row("") { HStack(spacing: 10) { Pill("Check now", height: 32) { u.check() }; if u.available != nil { Pill("Update now", fill: m.accent, height: 32) { u.install() } } } }
                    Text(u.status).font(.system(size: 13)).foregroundStyle(DIM).padding(.leading, 130)
                }
            }
            Card("SOUND") {
                row("Volume") { Slider(value: $m.volume, in: 0...1.5) }
                note("Overall level of everything ROLLBOX plays.")
                row("Metronome") { HStack { Toggle("", isOn: $m.metro).labelsHidden().toggleStyle(.switch); Slider(value: $m.metroVol, in: 0.05...1) } }
                note("Clicks on every beat, higher on beat 1. With the FLX4 it plays only in your headphones. With the test beat or no music it plays on your Mac.")
                row("Drum timing") {
                    HStack(spacing: 10) {
                        Pill("◀ Earlier", height: 32) { m.timing = max(-40, m.timing - 5) }
                        Text(m.timing == 0 ? "On the beat" : m.timing < 0 ? "\(Int(-m.timing)) ms earlier" : "\(Int(m.timing)) ms later")
                            .font(.system(size: 14, weight: .semibold)).monospacedDigit().foregroundStyle(.white).frame(width: 130)
                        Pill("Later ▶", height: 32) { m.timing = min(40, m.timing + 5) }
                        if m.timing != 0 { Pill("Reset", height: 32) { m.timing = 0 } }
                    }
                }
                note("Leave this alone unless the drum rolls sound slightly off. Play Test beat or a track, hold a roll: if the drums come in just after the kick, press Earlier. If they come in just before it, press Later.")
                row("Sync") {
                    Toggle(isOn: $m.useLink) { Text("Sync to rekordbox's beat grid (Ableton Link)").foregroundStyle(.white) }.toggleStyle(.switch)
                }
                note(m.useLink ? (m.linkPeers > 0 ? "Connected. Rolls follow rekordbox's grid exactly." : "Waiting for rekordbox. In rekordbox, click LINK at the top of the screen, then LINK on each deck you play.") : "Off: ROLLBOX finds the beat by listening to the music.")
                row("Audio access") { Pill("Open permission settings", height: 32) { NSWorkspace.shared.open(PERMISSION_URL) } }
                note("If ROLLBOX can't hear rekordbox, switch ROLLBOX on under Screen & System Audio Recording.")
            }
        }
    }
    func row<V: View>(_ label: String, @ViewBuilder _ v: () -> V) -> some View {
        HStack(spacing: 0) { Text(label).foregroundStyle(DIM).frame(width: 130, alignment: .leading); v() }.font(.system(size: 14))
    }
    func note(_ s: String) -> some View { Text(s).font(.system(size: 12)).foregroundStyle(FAINT).padding(.leading, 130).padding(.bottom, 6) }
}

// MARK: - Color helpers
extension Color {
    init(hex: String) {
        let s = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#")); let v = UInt64(s, radix: 16) ?? 0x9d5cff
        self.init(.sRGB, red: Double((v >> 16) & 255) / 255, green: Double((v >> 8) & 255) / 255, blue: Double(v & 255) / 255)
    }
    var rgb: (Double, Double, Double) {
        let c = NSColor(self).usingColorSpace(.sRGB) ?? .white
        return (Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent))
    }
    var hex: String { let (r, g, b) = rgb; return String(format: "#%02x%02x%02x", Int(r * 255), Int(g * 255), Int(b * 255)) }
    var isLight: Bool { let (r, g, b) = rgb; return 0.2126 * r + 0.7152 * g + 0.0722 * b > 0.6 }
    func mix(_ o: Color, _ t: Double) -> Color {
        let (r, g, b) = rgb, (r2, g2, b2) = o.rgb
        return Color(.sRGB, red: r + (r2 - r) * t, green: g + (g2 - g) * t, blue: b + (b2 - b) * t)
    }
}
