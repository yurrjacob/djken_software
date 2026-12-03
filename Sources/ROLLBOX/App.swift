import SwiftUI
import AppKit
import AVFoundation

@main enum Main {
    static func main() {
        if CommandLine.arguments.contains("--selftest") { exit(SelfTest.run() ? 0 : 1) }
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
    }
}

// MARK: - Constants

let SOUND_NAMES = ["Kick", "Snare", "Clap", "Hi-Hat"]
struct KnobDef { let name: String; let def: Double; let eng: Int? }
let KNOBS = [KnobDef(name: "SOUND", def: 0.375, eng: nil), KnobDef(name: "PITCH", def: 0.5, eng: 1), KnobDef(name: "DRUMS", def: 0.8, eng: 0),
             KnobDef(name: "FILTER", def: 0.5, eng: 6), KnobDef(name: "FX LEVEL", def: 0.6, eng: 4), KnobDef(name: "TIME", def: 0.4, eng: 2),
             KnobDef(name: "FEEDBACK", def: 0.55, eng: 3), KnobDef(name: "SPACE", def: 0.5, eng: 5)]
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
        case 0..<8: return m.fx(t).name
        case 100..<108: return KNOBS[t - 100].name.capitalized
        case 200: return "Sets the BPM by hand"
        default: return "Drum sound for rolls"
        }
    }
    static let all = Array(0..<8) + Array(100..<108) + [200, 300, 301, 302, 303]
    static let defaultKeys: [String: Int] = ["a": 0, "s": 1, "d": 2, "f": 3, "z": 4, "x": 5, "c": 6, "v": 7, "t": 200, "q": 300, "w": 301, "e": 302, "r": 303]
}

struct Setup: Codable { var name: String; var slots: [Int]; var knobs: [Double] }

enum Tab: String, CaseIterable { case play = "Play", mapping = "Mapping", settings = "Settings" }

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
    @Published var audioText = "Open rekordbox"
    @Published var audioOK = false
    @Published var audioSilent = false
    @Published var midiDevices: [String] = []
    @Published var midiLog: [String] = []
    @Published var recording = false
    @Published var recNote = ""
    @Published var demoOn = false
    @Published var learnTarget: Int? = nil
    @Published var setups: [Setup] { didSet { UserDefaults.standard.set(try? JSONEncoder().encode(setups), forKey: "setups") } }
    @Published var setupName: String { didSet { UserDefaults.standard.set(setupName, forKey: "setup") } }
    @Published var learnMidi = true
    @Published var midiMap: [String: Int] { didSet { UserDefaults.standard.set(midiMap, forKey: "midimap") } }
    @Published var keyMap: [String: Int] { didSet { UserDefaults.standard.set(keyMap, forKey: "keymap") } }
    @Published var accentHex: String { didSet { UserDefaults.standard.set(accentHex, forKey: "accent") } }
    @Published var volume: Double { didSet { UserDefaults.standard.set(volume, forKey: "volume"); send(Event(kind: .vol, a: volume)) } }
    @Published var timing: Double { didSet { UserDefaults.standard.set(timing, forKey: "timing"); send(Event(kind: .offset, a: timing)) } }

    let io = AudioIO(), midi = MIDIIn(), demo = DemoPlayer(), updater = Updater()
    private(set) var engine: Engine?
    private var tempo: Tempo?
    private var held = [Set<String>](repeating: [], count: 8)
    private var timers: [Timer] = [], analysis: DispatchSourceTimer?
    private var lastClock = Date.distantPast, clockOn = false, lastSound = Date()
    private var recFile: AVAudioFile?, recRead = 0

    var accent: Color { Color(hex: accentHex) }
    var sound: Int { min(3, Int(knobs[0] * 4)) }

    init() {
        let d = UserDefaults.standard
        knobs = (d.array(forKey: "knobs") as? [Double]) ?? KNOBS.map(\.def)
        let saved = ((d.array(forKey: "slots") as? [Int]) ?? []).compactMap { FX(rawValue: $0) }
        slots = saved.count == 4 ? saved : [.hpfecho, .crushecho, .riser, .reverb]
        midiMap = ((d.dictionary(forKey: "midimap") as? [String: Int]) ?? [:]).filter { $0.key.contains(":") } // drop the old format
        setups = (d.data(forKey: "setups").flatMap { try? JSONDecoder().decode([Setup].self, from: $0) }) ?? []
        setupName = d.string(forKey: "setup") ?? "Main"
        keyMap = (d.dictionary(forKey: "keymap") as? [String: Int]) ?? Target.defaultKeys
        accentHex = d.string(forKey: "accent") ?? COLORS[0]
        volume = d.object(forKey: "volume") as? Double ?? 1
        timing = d.object(forKey: "timing") as? Double ?? 0
        io.onEngine = { [weak self] e in DispatchQueue.main.async { self?.attach(e) } }
        midi.onNote = { [weak self] dev, ch, n, on in DispatchQueue.main.async { self?.midiNote(dev, ch, n, on) } }
        midi.onCC = { [weak self] dev, ch, c, v in DispatchQueue.main.async { self?.midiCC(dev, ch, c, v) } }
        midi.onClock = { [weak self] b in DispatchQueue.main.async { self?.lastClock = Date(); self?.clockOn = true; self?.send(Event(kind: .clock, a: b)) } }
        midi.onDevices = { [weak self] names in DispatchQueue.main.async { self?.midiDevices = names } }
        midi.start()
        if setups.isEmpty { setups = [Setup(name: "Main", slots: slots.map(\.rawValue), knobs: knobs)] }
        timers.append(Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.pollAudio() })
        timers.append(Timer.scheduledTimer(withTimeInterval: 1 / 30, repeats: true) { [weak self] _ in self?.refresh() })
        pollAudio()
        updater.startChecking()
        NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] ev in self?.key(ev) == true ? nil : ev }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in self?.io.stop(); self?.demo.stop() }
    }

    private func attach(_ e: Engine) {
        engine = e
        let t = Tempo(engine: e); tempo = t
        analysis?.cancel()
        let a = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
        a.schedule(deadline: .now() + 1, repeating: 1); a.setEventHandler { t.analyze() }; a.resume(); analysis = a
        for i in 0..<8 { sendKnob(i) }
        send(Event(kind: .vol, a: volume)); send(Event(kind: .offset, a: timing))
        bpmText = "···"; lastSound = Date()
    }
    private func pollAudio() {
        guard !demoOn else { return }
        io.poll()
        switch io.state {
        case .running(let dev): audioOK = true; audioText = "rekordbox → \(dev)"
        case .waiting(let s): audioOK = false; audioText = s
        case .failed(let s): audioOK = false; audioText = s
        }
    }
    func toggleDemo() {
        if demoOn {
            demo.stop(); demoOn = false; engine = nil; pollAudio()
        } else {
            io.stop()
            do { attach(try demo.start()); demoOn = true; audioOK = true; audioText = "Test beat on your Mac's speakers" }
            catch { audioText = "Couldn't start the test beat"; pollAudio() }
        }
    }
    private func refresh() {
        if clockOn && Date().timeIntervalSince(lastClock) > 1 { clockOn = false; send(Event(kind: .clock, a: 0)) }
        guard let e = engine else { return }
        let showing = e.locked || e.tapMode || e.clockBpm > 0
        if showing || bpmText != "···" { bpmText = String(format: "%.1f", e.bpm) }
        tapMode = e.tapMode; locked = showing
        stateText = e.tapMode ? "TAPPED" : e.clockBpm > 0 ? "MIDI CLOCK" : e.locked ? "LOCKED" : "LISTENING"
        let b = e.statBeat, f = b - b.rounded(.down)
        beat = f < 0.4 ? ((Int(b.rounded(.down)) % 4) + 4) % 4 : -1
        if e.pkIn > 0.003 { lastSound = Date() }; e.pkIn = 0
        audioSilent = !demoOn && audioOK && Date().timeIntervalSince(lastSound) > 8
        drainRecording()
    }
    func send(_ ev: Event) { engine?.post(ev) }

    // pads: 0-3 rolls, 4-7 effect slots
    func fx(_ i: Int) -> FX { i < 4 ? [.r1, .r2, .r4, .r8][i] : slots[i - 4] }
    func on(_ i: Int, _ src: String) {
        let first = held[i].isEmpty; held[i].insert(src)
        if first { send(Event(kind: .padOn, id: fx(i).rawValue)); padsOn[i] = true; midi.light(note: lpdNote(i), on: true) }
    }
    func off(_ i: Int, _ src: String) {
        guard held[i].remove(src) != nil, held[i].isEmpty else { return }
        send(Event(kind: .padOff, id: fx(i).rawValue)); padsOn[i] = false; midi.light(note: lpdNote(i), on: false)
    }
    func setSlot(_ s: Int, _ f: FX) {
        for src in held[s + 4] { off(s + 4, src) }
        slots[s] = f; UserDefaults.standard.set(slots.map(\.rawValue), forKey: "slots")
    }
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
        for i in 4..<8 { for src in held[i] { off(i, src) } }
        let sl = st.slots.compactMap { FX(rawValue: $0) }; if sl.count == 4 { slots = sl; UserDefaults.standard.set(st.slots, forKey: "slots") }
        if st.knobs.count == 8 { for i in 0..<8 { setKnob(i, st.knobs[i]) } }
        setupName = name
    }
    func saveSetup() {
        let cur = Setup(name: setupName, slots: slots.map(\.rawValue), knobs: knobs)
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
            send(Event(kind: .rec, a: 0)); drainRecording(); recFile = nil; recording = false; recNote = "Saved to Music › ROLLBOX"
            return
        }
        let dir = FileManager.default.urls(for: .musicDirectory, in: .userDomainMask)[0].appendingPathComponent("ROLLBOX")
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
let PERMISSION_URL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture")!

struct ContentView: View {
    @EnvironmentObject var m: Model
    @EnvironmentObject var u: Updater
    var body: some View {
        ZStack {
            BG.ignoresSafeArea()
            VStack(spacing: 0) {
                if u.available != nil { UpdateBar() }
                Header().padding(.horizontal, 32).padding(.top, 22)
                Group {
                    switch m.tab {
                    case .play: VStack { Spacer(); Unit(); Spacer() }
                    case .mapping: MappingView().padding(.top, 24)
                    case .settings: SettingsView().padding(.top, 24)
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
                Footer().padding(.bottom, 20)
            }
        }
        .tint(m.accent)
    }
}

struct UpdateBar: View {
    @EnvironmentObject var u: Updater
    @EnvironmentObject var m: Model
    var body: some View {
        HStack(spacing: 14) {
            Text(u.busy ? u.status : "A new version of ROLLBOX is ready.").font(.system(size: 13, weight: .medium))
            if !u.busy { Chip("Update now", fill: m.accent, text: Color(hex: m.accentHex).isLight ? .black : .white) { u.install() } }
        }
        .frame(maxWidth: .infinity).padding(.vertical, 10).background(m.accent.opacity(0.18))
    }
}

struct Header: View {
    @EnvironmentObject var m: Model
    var body: some View {
        ZStack {
            HStack(spacing: 28) {
                Text("ROLLBOX").font(.system(size: 13, weight: .bold)).tracking(4)
                HStack(spacing: 4) {
                    ForEach(Tab.allCases, id: \.self) { t in
                        Button { m.tab = t } label: {
                            Text(t.rawValue).font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(m.tab == t ? Color.white : Color.white.opacity(0.45))
                                .padding(.horizontal, 14).frame(height: 32)
                                .background(Capsule().fill(m.tab == t ? CARD2 : Color.clear))
                                .overlay(Capsule().stroke(m.tab == t ? LINE : Color.clear))
                        }.buttonStyle(.plain)
                    }
                }
                Menu {
                    ForEach(m.setups, id: \.name) { st in
                        Button { m.loadSetup(st.name) } label: { Text(st.name == m.setupName ? "✓ " + st.name : "    " + st.name) }
                    }
                    Divider()
                    Button("Save changes to “\(m.setupName)”") { m.saveSetup() }
                    Button("Save as new setup…") { m.saveSetupAs() }
                    if m.setups.count > 1 { Button("Delete “\(m.setupName)”") { m.deleteSetup() } }
                } label: {
                    Text("Setup: \(m.setupName)").font(.system(size: 12, weight: .semibold))
                }
                .menuStyle(.borderlessButton).fixedSize().padding(.horizontal, 14).frame(height: 32)
                .background(Capsule().fill(CARD2)).overlay(Capsule().stroke(LINE))
                Spacer()
                if m.tapMode { Chip("AUTO BPM") { m.send(Event(kind: .auto)) } }
                Chip(m.demoOn ? "■ Stop test beat" : "▶ Test beat", fill: m.demoOn ? m.accent.opacity(0.35) : nil) { m.toggleDemo() }
                Chip(m.recording ? "● REC" : "REC", fill: m.recording ? BAD : nil) { m.toggleRec() }
            }
            VStack(spacing: 6) {
                Text(m.bpmText).font(.system(size: 52, weight: .semibold, design: .rounded)).monospacedDigit()
                    .foregroundStyle(m.bpmText == "···" ? Color.white.opacity(0.25) : .white)
                HStack(spacing: 10) {
                    Text(m.stateText).font(.system(size: 11, weight: .semibold)).tracking(2)
                    HStack(spacing: 6) { ForEach(0..<4, id: \.self) { i in Circle().fill(i == m.beat ? m.accent : Color.white.opacity(0.15)).frame(width: 6, height: 6) } }
                }.foregroundStyle(m.locked ? OK : Color.white.opacity(0.45))
            }
            .contentShape(Rectangle()).onTapGesture { m.tap() }.help("Click to tap the tempo")
        }
    }
}

struct Chip: View {
    let title: String, fill: Color?, text: Color, action: () -> Void
    init(_ t: String, fill: Color? = nil, text: Color = .white, action: @escaping () -> Void) { title = t; self.fill = fill; self.text = text; self.action = action }
    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: 12, weight: .semibold)).tracking(0.5).foregroundStyle(text).padding(.horizontal, 16).frame(height: 34)
                .background(Capsule().fill(fill ?? CARD2)).overlay(Capsule().stroke(LINE))
        }.buttonStyle(.plain)
    }
}

struct Footer: View {
    @EnvironmentObject var m: Model
    var body: some View {
        let lpd = m.midiDevices.first { $0.lowercased().contains("lpd") }
        HStack(spacing: 28) {
            Status(ok: !m.midiDevices.isEmpty, text: lpd != nil ? "LPD8" : m.midiDevices.first ?? "No controller (keyboard and mouse still work)")
            Status(ok: m.audioOK && !m.audioSilent, text: m.audioSilent ? "No sound from rekordbox yet" : m.audioText)
            if m.audioSilent { Button("Allow audio") { NSWorkspace.shared.open(PERMISSION_URL) }.buttonStyle(.link) }
            if !m.recNote.isEmpty { Text(m.recNote).foregroundStyle(.white.opacity(0.7)) }
        }.font(.system(size: 12))
    }
}
struct Status: View {
    let ok: Bool, text: String
    var body: some View {
        HStack(spacing: 8) { Circle().fill(ok ? OK : BAD).frame(width: 7, height: 7); Text(text).foregroundStyle(.white.opacity(0.5)) }
    }
}

// MARK: - Play

struct Unit: View {
    @EnvironmentObject var m: Model
    var body: some View {
        HStack(alignment: .top, spacing: 40) {
            VStack(alignment: .leading, spacing: 14) {
                Label2("EFFECTS")
                HStack(spacing: 14) { ForEach(4..<8, id: \.self) { PadView(i: $0) } }
                HStack {
                    Label2("DRUM ROLLS"); Spacer()
                    HStack(spacing: 6) {
                        ForEach(0..<4, id: \.self) { s in
                            Button { m.pickSound(s) } label: {
                                Text(SOUND_NAMES[s].uppercased()).font(.system(size: 11, weight: .bold)).tracking(1).padding(.horizontal, 11).padding(.vertical, 5)
                                    .foregroundStyle(m.sound == s ? Color.black : Color.white.opacity(0.5))
                                    .background(Capsule().fill(m.sound == s ? Color.white : Color.clear)).overlay(Capsule().stroke(LINE))
                            }.buttonStyle(.plain)
                        }
                    }
                }.padding(.top, 10)
                HStack(spacing: 14) { ForEach(0..<4, id: \.self) { PadView(i: $0) } }
            }.frame(width: 538)
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(84), spacing: 10), count: 4), spacing: 16) {
                ForEach(0..<8, id: \.self) { KnobView(i: $0) }
            }.padding(.top, 26)
        }
        .padding(32)
        .background(RoundedRectangle(cornerRadius: 28).fill(CARD))
        .overlay(RoundedRectangle(cornerRadius: 28).stroke(LINE))
        .shadow(color: .black.opacity(0.5), radius: 40, y: 30)
    }
}

struct Label2: View {
    let t: String; init(_ t: String) { self.t = t }
    var body: some View { Text(t).font(.system(size: 11, weight: .semibold)).tracking(2).foregroundStyle(Color.white.opacity(0.45)) }
}

struct PadView: View {
    @EnvironmentObject var m: Model
    let i: Int
    @State private var pressed = false
    var body: some View {
        let on = m.padsOn[i], txt = Color(hex: m.accentHex).isLight ? Color.black : Color.white
        ZStack(alignment: .bottomLeading) {
            RoundedRectangle(cornerRadius: 18)
                .fill(on ? AnyShapeStyle(LinearGradient(colors: [m.accent.mix(.white, 0.22), m.accent.mix(.black, 0.18)], startPoint: .topLeading, endPoint: .bottomTrailing))
                         : AnyShapeStyle(CARD2))
                .overlay(RoundedRectangle(cornerRadius: 18).stroke(on ? m.accent.mix(.white, 0.35) : LINE))
                .shadow(color: on ? m.accent.opacity(0.45) : .clear, radius: 20)
            VStack(alignment: .leading) {
                Text("\(i + 1) · \(m.keyLabel(i))").font(.system(size: 11, weight: .semibold)).opacity(on ? 0.65 : 0.3)
                Spacer()
                Text(m.fx(i).name).font(.system(size: 15, weight: .semibold))
            }.foregroundStyle(on ? txt : .white).padding(14)
            if i >= 4 {
                Menu {
                    ForEach(FX.groups, id: \.0) { g in
                        Section(g.0) { ForEach(g.1, id: \.self) { f in Button(f.name) { m.setSlot(i - 4, f) } } }
                    }
                } label: { Image(systemName: "chevron.down").font(.system(size: 11, weight: .semibold)) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().foregroundStyle(on ? txt : .white.opacity(0.5))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing).padding(12)
            }
        }
        .frame(width: 124, height: 124)
        .scaleEffect(on ? 0.97 : 1).animation(.easeOut(duration: 0.06), value: on)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { _ in if !pressed { pressed = true; m.on(i, "mouse") } }
            .onEnded { _ in pressed = false; m.off(i, "mouse") })
    }
}

struct KnobView: View {
    @EnvironmentObject var m: Model
    let i: Int
    @State private var start: Double? = nil
    var body: some View {
        let v = m.knobs[i]
        VStack(spacing: 8) {
            ZStack {
                Circle().trim(from: 0, to: 0.75).stroke(Color(hex: "#2c2838"), style: StrokeStyle(lineWidth: 5, lineCap: .round)).rotationEffect(.degrees(135))
                Circle().trim(from: 0, to: 0.75 * v).stroke(m.accent, style: StrokeStyle(lineWidth: 5, lineCap: .round)).rotationEffect(.degrees(135))
                Text(m.knobText(i)).font(.system(size: 12, weight: .semibold)).monospacedDigit()
            }
            .frame(width: 52, height: 52)
            Text("K\(i + 1) \(KNOBS[i].name)").font(.system(size: 10, weight: .semibold)).tracking(1).foregroundStyle(.white.opacity(0.45)).lineLimit(1)
        }
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { g in if start == nil { start = v }; m.setKnob(i, start! - g.translation.height / 180) }
            .onEnded { _ in start = nil })
        .onTapGesture(count: 2) { m.setKnob(i, KNOBS[i].def) }
    }
}

// MARK: - Mapping

struct MappingView: View {
    @EnvironmentObject var m: Model
    var body: some View {
        HStack(alignment: .top, spacing: 24) {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("Controls").font(.system(size: 18, weight: .semibold)); Spacer()
                    Chip("Reset to LPD8 defaults") { m.resetMappings() }
                }.padding(.bottom, 6)
                Text("Click a box, then hit a pad, turn a knob or press a key. Esc cancels.").font(.system(size: 13)).foregroundStyle(.white.opacity(0.5)).padding(.bottom, 14)
                HStack { col("CONTROL", 110); col("WHAT IT DOES", 150); col("CONTROLLER", 220); col("KEYBOARD", 100); Spacer() }.padding(.horizontal, 14).padding(.bottom, 6)
                ScrollView {
                    VStack(spacing: 6) { ForEach(Target.all, id: \.self) { MapRow(t: $0) } }
                }
            }
            .padding(24).frame(width: 690).background(RoundedRectangle(cornerRadius: 22).fill(CARD)).overlay(RoundedRectangle(cornerRadius: 22).stroke(LINE))
            VStack(alignment: .leading, spacing: 12) {
                Text("Test your controller").font(.system(size: 18, weight: .semibold))
                Text(m.midiDevices.isEmpty ? "No MIDI controller plugged in. Everything still works with the mouse and keyboard, and Test beat lets you hear it." : "Connected: " + m.midiDevices.joined(separator: ", "))
                    .font(.system(size: 13)).foregroundStyle(.white.opacity(0.55)).fixedSize(horizontal: false, vertical: true)
                if m.flxPads {
                    Text("Want the FLX4's pads to play ROLLBOX? In rekordbox, put a deck's pads in SAMPLER mode with empty sampler slots. Then click a Controller box here and hit the FLX4 pad.")
                        .font(.system(size: 13)).foregroundStyle(.white.opacity(0.75)).fixedSize(horizontal: false, vertical: true)
                        .padding(12).background(RoundedRectangle(cornerRadius: 12).fill(m.accent.opacity(0.15)))
                }
                Label2("INCOMING").padding(.top, 6)
                VStack(alignment: .leading, spacing: 6) {
                    if m.midiLog.isEmpty { Text("Hit a pad or turn a knob…").foregroundStyle(.white.opacity(0.35)) }
                    ForEach(Array(m.midiLog.enumerated()), id: \.offset) { i, s in
                        Text(s).font(.system(size: 13, design: .monospaced)).foregroundStyle(i == 0 ? m.accent : .white.opacity(0.6))
                    }
                }
                Spacer()
            }
            .padding(24).frame(width: 320).frame(maxHeight: .infinity).background(RoundedRectangle(cornerRadius: 22).fill(CARD)).overlay(RoundedRectangle(cornerRadius: 22).stroke(LINE))
        }
        .padding(.horizontal, 32).padding(.bottom, 16)
    }
    func col(_ s: String, _ w: CGFloat) -> some View { Label2(s).frame(width: w, alignment: .leading) }
}

struct MapRow: View {
    @EnvironmentObject var m: Model
    let t: Int
    var body: some View {
        HStack {
            Text(Target.name(t)).font(.system(size: 13, weight: .semibold)).frame(width: 110, alignment: .leading)
            Text(Target.does(t, m)).font(.system(size: 13)).foregroundStyle(.white.opacity(0.55)).lineLimit(1).frame(width: 150, alignment: .leading)
            cell(midi: true).frame(width: 220, alignment: .leading)
            cell(midi: false).frame(width: 100, alignment: .leading).opacity((100..<108).contains(t) ? 0 : 1)
            Spacer()
            Button { m.clearMapping(t) } label: { Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundStyle(.white.opacity(0.35)) }
                .buttonStyle(.plain).help("Clear")
        }
        .padding(.horizontal, 14).frame(height: 40)
        .background(RoundedRectangle(cornerRadius: 10).fill(CARD2.opacity(0.6)))
    }
    func cell(midi: Bool) -> some View {
        let active = m.learnTarget == t && m.learnMidi == midi
        let label = active ? (midi ? "Hit a control…" : "Press a key…") : midi ? m.midiLabel(t) : m.keyLabel(t)
        return Button { m.learn(t, midi: midi) } label: {
            Text(label).font(.system(size: 12, weight: .semibold)).lineLimit(1).truncationMode(.tail).padding(.horizontal, 12).frame(height: 28)
                .foregroundStyle(active ? Color.white : label == "Not set" ? Color.white.opacity(0.3) : Color.white)
                .background(Capsule().fill(active ? m.accent.opacity(0.35) : BG))
                .overlay(Capsule().stroke(active ? m.accent : LINE))
        }.buttonStyle(.plain)
    }
}

// MARK: - Settings

struct SettingsView: View {
    @EnvironmentObject var m: Model
    @EnvironmentObject var u: Updater
    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            section("Look") {
                row("Color") {
                    HStack(spacing: 10) {
                        ForEach(COLORS, id: \.self) { c in
                            Circle().fill(Color(hex: c)).frame(width: 26, height: 26)
                                .overlay(Circle().stroke(Color.white, lineWidth: m.accentHex == c ? 2 : 0).padding(-3))
                                .onTapGesture { m.accentHex = c }
                        }
                        ColorPicker("", selection: Binding(get: { m.accent }, set: { m.accentHex = $0.hex }), supportsOpacity: false).labelsHidden()
                    }
                }
            }
            section("Sound") {
                row("Volume") { Slider(value: $m.volume, in: 0...1.5) }
                row("Drum timing") { Slider(value: $m.timing, in: -40...40) }
                hint("Move drum timing if rolls land early or late.")
                row("Tempo") { HStack { Chip("÷2") { m.send(Event(kind: .scale, a: 0.5)) }; Chip("×2") { m.send(Event(kind: .scale, a: 2)) }; Chip("Auto BPM") { m.send(Event(kind: .auto)) } } }
                row("Permission") { Chip("Open audio permission") { NSWorkspace.shared.open(PERMISSION_URL) } }
                hint("If ROLLBOX can't hear rekordbox, switch ROLLBOX on under Screen & System Audio Recording.")
            }
            section("Updates") {
                row("Version") {
                    HStack(spacing: 12) {
                        Text(u.versionText).monospacedDigit()
                        Chip("Check now") { u.check() }
                        if u.available != nil { Chip("Update now", fill: m.accent) { u.install() } }
                        Text(u.status).foregroundStyle(.white.opacity(0.5))
                    }
                }
                hint("ROLLBOX checks for new versions by itself. When one is ready, a bar appears at the top: one click updates it.")
            }
        }
        .padding(28).frame(width: 640, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 22).fill(CARD)).overlay(RoundedRectangle(cornerRadius: 22).stroke(LINE))
        .frame(maxHeight: .infinity, alignment: .top)
    }
    func section<V: View>(_ t: String, @ViewBuilder _ v: () -> V) -> some View {
        VStack(alignment: .leading, spacing: 12) { Label2(t.uppercased()); v() }
    }
    func row<V: View>(_ label: String, @ViewBuilder _ v: () -> V) -> some View {
        HStack { Text(label).foregroundStyle(.white.opacity(0.55)).frame(width: 110, alignment: .leading); v() }.font(.system(size: 13))
    }
    func hint(_ s: String) -> some View { Text(s).font(.system(size: 12)).foregroundStyle(.white.opacity(0.4)).padding(.leading, 110) }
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
