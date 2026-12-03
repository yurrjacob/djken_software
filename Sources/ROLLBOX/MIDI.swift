import Foundation
import CoreMIDI

// Which kind of controller a message came from. Keeps LPD8 and FLX4 mappings apart.
enum Device: String { case lpd, ddj, other
    static func of(_ name: String) -> Device {
        let n = name.lowercased()
        return n.contains("lpd") ? .lpd : (n.contains("ddj") || n.contains("xdj") || n.contains("flx")) ? .ddj : .other
    }
    var label: String { self == .lpd ? "LPD8" : self == .ddj ? "FLX4" : "MIDI" }
}

// Listens to every MIDI input and can light the LPD8's pads. Callbacks arrive on the CoreMIDI thread.
final class MIDIIn {
    var onNote: ((_ dev: Device, _ ch: Int, _ note: Int, _ on: Bool) -> Void)?
    var onCC: ((_ dev: Device, _ ch: Int, _ cc: Int, _ value: Int) -> Void)?
    var onClock: ((_ bpm: Double) -> Void)?
    var onProgram: ((_ dev: Device, _ value: Int) -> Void)? // LPD8 in PROG CHNG mode: each pad sends a program number
    var onDevices: (([String]) -> Void)?
    private var client = MIDIClientRef(), port = MIDIPortRef(), outPort = MIDIPortRef()
    private var sources: [Int: Device] = [:]
    private var clock: [UInt64] = [], lastClock: UInt64 = 0
    var lpdChannel = 0 // learned from what the LPD8 sends, used to light its pads

    func start() {
        MIDIClientCreateWithBlock("ROLLBOX" as CFString, &client) { [weak self] _ in DispatchQueue.main.async { self?.connectAll() } }
        MIDIInputPortCreateWithBlock(client, "in" as CFString, &port) { [weak self] list, ref in
            guard let self else { return }
            let dev = self.sources[Int(bitPattern: ref)] ?? .other
            for p in list.unsafeSequence() {
                let len = Int(p.pointee.length)
                withUnsafeBytes(of: p.pointee.data) { raw in self.parse(Array(raw.prefix(len)), p.pointee.timeStamp, dev) }
            }
        }
        MIDIOutputPortCreate(client, "out" as CFString, &outPort)
        connectAll()
    }
    private func name(_ obj: MIDIObjectRef) -> String {
        var s: Unmanaged<CFString>?
        return MIDIObjectGetStringProperty(obj, kMIDIPropertyDisplayName, &s) == noErr ? (s?.takeRetainedValue() as String?) ?? "" : ""
    }
    private func connectAll() {
        var names: [String] = []
        for i in 0..<MIDIGetNumberOfSources() {
            let src = MIDIGetSource(i), n = name(src)
            sources[i + 1] = Device.of(n)
            MIDIPortConnectSource(port, src, UnsafeMutableRawPointer(bitPattern: i + 1))
            names.append(n)
        }
        onDevices?(names)
    }

    // pad light on the LPD8: echo the pad's note back (harmless if the controller ignores it)
    func light(note: Int, on: Bool) {
        var dest: MIDIEndpointRef?
        for i in 0..<MIDIGetNumberOfDestinations() where Device.of(name(MIDIGetDestination(i))) == .lpd { dest = MIDIGetDestination(i); break }
        guard let dest else { return }
        let bytes: [UInt8] = [UInt8((on ? 0x90 : 0x80) | (lpdChannel & 0x0F)), UInt8(note & 0x7F), on ? 127 : 0]
        var list = MIDIPacketList()
        let p = MIDIPacketListInit(&list)
        _ = MIDIPacketListAdd(&list, MemoryLayout<MIDIPacketList>.size, p, 0, bytes.count, bytes)
        MIDISend(outPort, dest, &list)
    }

    private func parse(_ b: [UInt8], _ ts: MIDITimeStamp, _ dev: Device) {
        var i = 0
        while i < b.count {
            let st = b[i]
            if st == 0xF8 { tick(ts); i += 1; continue }
            if st >= 0xF0 { i += 1; continue }
            guard st & 0x80 != 0, i + 1 < b.count else { i += 1; continue }
            let type = st & 0xF0, ch = Int(st & 0x0F), d1 = Int(b[i + 1])
            if type == 0xC0 { onProgram?(dev, d1); i += 2; continue }
            if type == 0xD0 { i += 2; continue }
            guard i + 2 < b.count else { break }
            let d2 = Int(b[i + 2])
            if dev == .lpd { lpdChannel = ch }
            switch type {
            case 0x90: onNote?(dev, ch, d1, d2 > 0)
            case 0x80: onNote?(dev, ch, d1, false)
            case 0xB0: onCC?(dev, ch, d1, d2)
            default: break
            }
            i += 3
        }
    }
    private func tick(_ ts: MIDITimeStamp) { // MIDI clock: 24 ticks per beat
        let t = ts == 0 ? mach_absolute_time() : ts
        if lastClock > 0 && t - lastClock > 500_000_000 { clock.removeAll() } // gap: clock stopped
        lastClock = t; clock.append(t); if clock.count > 97 { clock.removeFirst() }
        guard clock.count >= 25 else { return }
        var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb)
        let secs = Double(clock.last! - clock.first!) * Double(tb.numer) / Double(tb.denom) / 1e9
        onClock?((60 * Double(clock.count - 1) / 24 / secs * 100).rounded() / 100)
    }
}
