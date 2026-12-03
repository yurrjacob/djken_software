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
            ContentView().environmentObject(m).frame(minWidth: 1100, minHeight: 720).preferredColorScheme(.dark)
        }
        .windowStyle(.hiddenTitleBar)
    }
}

// MARK: - Model

let SOUND_NAMES = ["Kick", "Snare", "Clap", "Hi-Hat"]
struct KnobDef { let name: String; let def: Double; let eng: Int? }
let KNOBS = [KnobDef(name: "SOUND", def: 0.375, eng: nil), KnobDef(name: "PITCH", def: 0.5, eng: 1), KnobDef(name: "DRUMS", def: 0.8, eng: 0),
             KnobDef(name: "FILTER", def: 0.5, eng: 6), KnobDef(name: "FX LEVEL", def: 0.6, eng: 4), KnobDef(name: "TIME", def: 0.4, eng: 2),
             KnobDef(name: "FEEDBACK", def: 0.55, eng: 3), KnobDef(name: "SPACE", def: 0.5, eng: 5)]
let PAD_KEYS = ["a", "s", "d", "f", "z", "x", "c", "v"]
let COLORS = ["#9d5cff", "#ff6a1f", "#22d3ee", "#ff4fa3", "#3ddc97", "#ff4d5e", "#facc15", "#f2f2f4"]

final class Model: ObservableObject {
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
    @Published var midiText = "Plug in LPD8"
    @Published var midiOK = false
    @Published var recording = false
    @Published var recNote = ""
    @Published var learning = false
    @Published var armed: Int? = nil // 0-7 pads, 100+ knobs
    @Published var accentHex: String { didSet { UserDefaults.standard.set(accentHex, forKey: "accent") } }
    @Published var volume: Double { didSet { UserDefaults.standard.set(volume, forKey: "volume"); send(Event(kind: .vol, a: volume)) } }
    @Published var timing: Double { didSet { UserDefaults.standard.set(timing, forKey: "timing"); send(Event(kind: .offset, a: timing)) } }
    @Published var showSettings = false

    let io = AudioIO(), midi = MIDIIn()
    private(set) var engine: Engine?
    private var tempo: Tempo?
    private var held = [Set<String>](repeating: [], count: 8)
    private var map: [String: Int] = (UserDefaults.standard.dictionary(forKey: "midimap") as? [String: Int]) ?? [:]
    private var timers: [Timer] = [], analysis: DispatchSourceTimer?
    private var lastClock = Date.distantPast, clockOn = false
    private var recFile: AVAudioFile?, recRead = 0

    var accent: Color { Color(hex: accentHex) }
    var sound: Int { min(3, Int(knobs[0] * 4)) }

    init() {
        let d = UserDefaults.standard
        knobs = (d.array(forKey: "knobs") as? [Double]) ?? KNOBS.map(\.def)
        slots = ((d.array(forKey: "slots") as? [Int]) ?? [5, 7, 8, 15]).compactMap { FX(rawValue: $0) }
        if slots.count != 4 { slots = [.hpfecho, .crushecho, .riser, .reverb] }
        accentHex = d.string(forKey: "accent") ?? COLORS[0]
        volume = d.object(forKey: "volume") as? Double ?? 1
        timing = d.object(forKey: "timing") as? Double ?? 0
        io.onEngine = { [weak self] e in DispatchQueue.main.async { self?.attach(e) } }
        midi.onNote = { [weak self] n, on in DispatchQueue.main.async { self?.midiNote(n, on) } }
        midi.onCC = { [weak self] c, v in DispatchQueue.main.async { self?.midiCC(c, v) } }
        midi.onClock = { [weak self] b in DispatchQueue.main.async { self?.lastClock = Date(); self?.clockOn = true; self?.send(Event(kind: .clock, a: b)) } }
        midi.onDevices = { [weak self] names in DispatchQueue.main.async {
            let lpd = names.first { $0.lowercased().contains("lpd") }
            self?.midiOK = !names.isEmpty; self?.midiText = lpd.map { _ in "LPD8" } ?? names.first ?? "Plug in LPD8"
        } }
        midi.start()
        timers.append(Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.pollAudio() })
        timers.append(Timer.scheduledTimer(withTimeInterval: 1 / 30, repeats: true) { [weak self] _ in self?.refresh() })
        pollAudio()
        NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] ev in self?.key(ev) == true ? nil : ev }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in self?.io.stop() }
    }

    private func attach(_ e: Engine) {
        engine = e
        let t = Tempo(engine: e); tempo = t
        analysis?.cancel()
        let a = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
        a.schedule(deadline: .now() + 1, repeating: 1); a.setEventHandler { t.analyze() }; a.resume(); analysis = a
        for i in 0..<8 { sendKnob(i) }
        send(Event(kind: .vol, a: volume)); send(Event(kind: .offset, a: timing))
    }
    private func pollAudio() {
        io.poll()
        switch io.state {
        case .running(let dev): audioOK = true; audioText = "rekordbox → \(dev)"
        case .waiting(let s): audioOK = false; audioText = s
        case .failed(let s): audioOK = false; audioText = s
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
        drainRecording()
    }
    func send(_ ev: Event) { engine?.post(ev) }

    // pads: 0-3 rolls, 4-7 effect slots
    func fx(_ i: Int) -> FX { i < 4 ? [.r1, .r2, .r4, .r8][i] : slots[i - 4] }
    func on(_ i: Int, _ src: String) {
        if learning { armed = i; return }
        let first = held[i].isEmpty; held[i].insert(src)
        if first { send(Event(kind: .padOn, id: fx(i).rawValue)); padsOn[i] = true }
    }
    func off(_ i: Int, _ src: String) {
        guard held[i].remove(src) != nil, held[i].isEmpty else { return }
        send(Event(kind: .padOff, id: fx(i).rawValue)); padsOn[i] = false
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

    // MIDI: LPD8 factory notes 36-43 and CC 70-77 (mk2) or 1-8 (mk1), plus anything learned
    private func midiNote(_ n: Int, _ isOn: Bool) {
        if learning, isOn, let a = armed { bind("n\(n)", a); return }
        guard let i = map["n\(n)"] ?? ((36...43).contains(n) ? n - 36 : nil), i < 8 else { return }
        isOn ? on(i, "midi\(n)") : off(i, "midi\(n)")
    }
    private func midiCC(_ c: Int, _ v: Int) {
        if learning, let a = armed { bind("c\(c)", a); return }
        let m = map["c\(c)"].map { $0 - 100 }
        guard let i = m ?? ((70...77).contains(c) ? c - 70 : (1...8).contains(c) ? c - 1 : nil), (0..<8).contains(i) else { return }
        setKnob(i, Double(v) / 127)
    }
    private func bind(_ key: String, _ target: Int) {
        map = map.filter { $0.value != target }; map[key] = target; armed = nil
        UserDefaults.standard.set(map, forKey: "midimap")
    }
    func resetMap() { map = [:]; UserDefaults.standard.removeObject(forKey: "midimap") }

    // keyboard: Q W E R sound, A S D F rolls, Z X C V effects, T tap
    private func key(_ ev: NSEvent) -> Bool {
        guard !showSettings, !ev.modifierFlags.contains(.command), let ch = ev.charactersIgnoringModifiers?.lowercased() else { return false }
        if ev.type == .keyDown && ev.isARepeat { return true }
        if let s = ["q", "w", "e", "r"].firstIndex(of: ch) { if ev.type == .keyDown { setKnob(0, (Double(s) + 0.5) / 4) }; return true }
        if ch == "t" { if ev.type == .keyDown { tap() }; return true }
        if let i = PAD_KEYS.firstIndex(of: ch) { ev.type == .keyDown ? on(i, "key") : off(i, "key"); return true }
        return false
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

// MARK: - Views

struct ContentView: View {
    @EnvironmentObject var m: Model
    var body: some View {
        ZStack {
            Color(hex: "#0b0a10").ignoresSafeArea()
            VStack(spacing: 0) {
                Header().padding(.horizontal, 32).padding(.top, 26)
                Spacer()
                Unit()
                Spacer()
                Footer().padding(.bottom, 22)
            }
        }
        .tint(m.accent)
        .sheet(isPresented: $m.showSettings) { SettingsView().environmentObject(m) }
    }
}

struct Header: View {
    @EnvironmentObject var m: Model
    var body: some View {
        ZStack {
            HStack {
                Text("ROLLBOX").font(.system(size: 13, weight: .bold)).tracking(4)
                Spacer()
                if m.tapMode { Chip("AUTO") { m.send(Event(kind: .auto)) } }
                Chip(m.recording ? "● REC" : "REC", fill: m.recording ? Color(hex: "#ff4d5e") : nil) { m.toggleRec() }
                Chip("⚙︎") { m.showSettings = true }
            }
            VStack(spacing: 8) {
                Text(m.bpmText).font(.system(size: 56, weight: .semibold, design: .rounded)).monospacedDigit()
                    .foregroundStyle(m.bpmText == "···" ? Color.white.opacity(0.25) : .white)
                HStack(spacing: 10) {
                    Text(m.stateText).font(.system(size: 11, weight: .semibold)).tracking(2)
                    HStack(spacing: 6) { ForEach(0..<4, id: \.self) { i in Circle().fill(i == m.beat ? m.accent : Color.white.opacity(0.15)).frame(width: 6, height: 6) } }
                }.foregroundStyle(m.locked ? Color(hex: "#3ddc97") : Color.white.opacity(0.45))
            }
            .contentShape(Rectangle()).onTapGesture { m.tap() }.help("Click or press T to tap the tempo")
        }
    }
}

struct Chip: View {
    let title: String, fill: Color?, action: () -> Void
    init(_ t: String, fill: Color? = nil, action: @escaping () -> Void) { title = t; self.fill = fill; self.action = action }
    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: 12, weight: .semibold)).tracking(1).padding(.horizontal, 16).frame(height: 36)
                .background(Capsule().fill(fill ?? Color(hex: "#1c1925"))).overlay(Capsule().stroke(Color(hex: "#2a2635")))
        }.buttonStyle(.plain)
    }
}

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
                            Button { m.setKnob(0, (Double(s) + 0.5) / 4) } label: {
                                Text(SOUND_NAMES[s].uppercased()).font(.system(size: 11, weight: .bold)).tracking(1).padding(.horizontal, 11).padding(.vertical, 5)
                                    .foregroundStyle(m.sound == s ? Color.black : Color.white.opacity(0.5))
                                    .background(Capsule().fill(m.sound == s ? Color.white : Color.clear)).overlay(Capsule().stroke(Color(hex: "#2a2635")))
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
        .background(RoundedRectangle(cornerRadius: 28).fill(Color(hex: "#14121b")))
        .overlay(RoundedRectangle(cornerRadius: 28).stroke(Color(hex: "#2a2635")))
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
                         : AnyShapeStyle(Color(hex: "#1c1925")))
                .overlay(RoundedRectangle(cornerRadius: 18).stroke(on ? m.accent.mix(.white, 0.35) : Color(hex: "#2a2635"),
                                                                   style: StrokeStyle(lineWidth: m.learning && m.armed == i ? 2 : 1, dash: m.learning && m.armed == i ? [5] : [])))
                .shadow(color: on ? m.accent.opacity(0.45) : .clear, radius: 20)
            VStack(alignment: .leading) {
                Text("\(i + 1) · \(PAD_KEYS[i].uppercased())").font(.system(size: 11, weight: .semibold)).opacity(on ? 0.65 : 0.3)
                Spacer()
                Text(m.fx(i).name).font(.system(size: 15, weight: .semibold))
            }.foregroundStyle(on ? txt : .white).padding(14)
            if i >= 4 {
                Menu {
                    ForEach(FX.slotChoices, id: \.self) { f in Button(f.name) { m.setSlot(i - 4, f) } }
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
        let v = m.knobs[i], armed = m.learning && m.armed == 100 + i
        VStack(spacing: 8) {
            ZStack {
                Circle().trim(from: 0, to: 0.75).stroke(Color(hex: "#2c2838"), style: StrokeStyle(lineWidth: 5, lineCap: .round)).rotationEffect(.degrees(135))
                Circle().trim(from: 0, to: 0.75 * v).stroke(m.accent, style: StrokeStyle(lineWidth: 5, lineCap: .round)).rotationEffect(.degrees(135))
                Text(m.knobText(i)).font(.system(size: 12, weight: .semibold)).monospacedDigit()
            }
            .frame(width: 52, height: 52)
            .overlay(Circle().stroke(m.accent, style: StrokeStyle(lineWidth: 2, dash: [4])).padding(-6).opacity(armed ? 1 : 0))
            Text("K\(i + 1) \(KNOBS[i].name)").font(.system(size: 10, weight: .semibold)).tracking(1).foregroundStyle(.white.opacity(0.45)).lineLimit(1)
        }
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { g in
                if m.learning { m.armed = 100 + i; return }
                if start == nil { start = v }
                m.setKnob(i, start! - g.translation.height / 180)
            }
            .onEnded { _ in start = nil })
        .onTapGesture(count: 2) { m.setKnob(i, KNOBS[i].def) }
    }
}

struct Footer: View {
    @EnvironmentObject var m: Model
    var body: some View {
        HStack(spacing: 28) {
            Status(ok: m.midiOK, text: m.midiText)
            Status(ok: m.audioOK, text: m.audioText)
            if !m.recNote.isEmpty { Text(m.recNote).foregroundStyle(.white.opacity(0.7)) }
            if m.learning { Text("Learn: click a pad or knob, then hit it on the LPD8").foregroundStyle(.white) ; Chip("DONE") { m.learning = false; m.armed = nil } }
        }.font(.system(size: 12))
    }
}
struct Status: View {
    let ok: Bool, text: String
    var body: some View {
        HStack(spacing: 8) { Circle().fill(ok ? Color(hex: "#3ddc97") : Color(hex: "#ff4d5e")).frame(width: 7, height: 7); Text(text).foregroundStyle(.white.opacity(0.5)) }
    }
}

struct SettingsView: View {
    @EnvironmentObject var m: Model
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Settings").font(.system(size: 18, weight: .semibold))
            row("Color") {
                HStack(spacing: 8) {
                    ForEach(COLORS, id: \.self) { c in
                        Circle().fill(Color(hex: c)).frame(width: 26, height: 26)
                            .overlay(Circle().stroke(Color.white, lineWidth: m.accentHex == c ? 2 : 0).padding(-3))
                            .onTapGesture { m.accentHex = c }
                    }
                    ColorPicker("", selection: Binding(get: { m.accent }, set: { m.accentHex = $0.hex }), supportsOpacity: false).labelsHidden()
                }
            }
            row("Volume") { Slider(value: $m.volume, in: 0...1.5) }
            row("Drum timing") { Slider(value: $m.timing, in: -40...40) }
            row("Tempo") { HStack { Chip("÷2") { m.send(Event(kind: .scale, a: 0.5)) }; Chip("×2") { m.send(Event(kind: .scale, a: 2)) }; Chip("AUTO") { m.send(Event(kind: .auto)) } } }
            row("Controller") { HStack { Chip("MIDI LEARN") { m.learning = true; m.showSettings = false }; Chip("RESET") { m.resetMap() } } }
            Text("Keyboard: Q W E R pick the drum, A S D F play rolls, Z X C V play effects, T taps the tempo.").font(.system(size: 13)).foregroundStyle(.white.opacity(0.55))
            Text("Drum timing: move it if drums land early or late.").font(.system(size: 13)).foregroundStyle(.white.opacity(0.55))
            HStack { Spacer(); Button("Done") { m.showSettings = false }.keyboardShortcut(.defaultAction) }
        }
        .padding(28).frame(width: 520)
    }
    func row<V: View>(_ label: String, @ViewBuilder _ v: () -> V) -> some View {
        HStack { Text(label).foregroundStyle(.white.opacity(0.55)).frame(width: 110, alignment: .leading); v() }
    }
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
