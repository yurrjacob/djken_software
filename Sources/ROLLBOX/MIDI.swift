import Foundation
import CoreMIDI

// Listens to every MIDI input (the LPD8 and anything else). Calls back on the CoreMIDI thread.
final class MIDIIn {
    var onNote: ((_ note: Int, _ on: Bool) -> Void)?
    var onCC: ((_ cc: Int, _ value: Int) -> Void)?
    var onClock: ((_ bpm: Double) -> Void)?
    var onDevices: (([String]) -> Void)?
    private var client = MIDIClientRef(), port = MIDIPortRef()
    private var clock: [UInt64] = [], lastClock: UInt64 = 0

    func start() {
        MIDIClientCreateWithBlock("ROLLBOX" as CFString, &client) { [weak self] _ in DispatchQueue.main.async { self?.connectAll() } }
        MIDIInputPortCreateWithBlock(client, "in" as CFString, &port) { [weak self] list, _ in
            guard let self else { return }
            for p in list.unsafeSequence() {
                let len = Int(p.pointee.length)
                withUnsafeBytes(of: p.pointee.data) { raw in self.parse(Array(raw.prefix(len)), p.pointee.timeStamp) }
            }
        }
        connectAll()
    }
    private func connectAll() {
        var names: [String] = []
        for i in 0..<MIDIGetNumberOfSources() {
            let src = MIDIGetSource(i)
            MIDIPortConnectSource(port, src, nil)
            var name: Unmanaged<CFString>?
            if MIDIObjectGetStringProperty(src, kMIDIPropertyDisplayName, &name) == noErr, let n = name?.takeRetainedValue() { names.append(n as String) }
        }
        onDevices?(names)
    }
    private func parse(_ b: [UInt8], _ ts: MIDITimeStamp) {
        var i = 0
        while i < b.count {
            let st = b[i]
            if st == 0xF8 { tick(ts); i += 1; continue }
            if st >= 0xF0 { i += 1; continue }
            guard st & 0x80 != 0, i + 1 < b.count else { i += 1; continue }
            let type = st & 0xF0, d1 = Int(b[i + 1])
            if type == 0xC0 || type == 0xD0 { i += 2; continue }
            guard i + 2 < b.count else { break }
            let d2 = Int(b[i + 2])
            switch type {
            case 0x90: onNote?(d1, d2 > 0)
            case 0x80: onNote?(d1, false)
            case 0xB0: onCC?(d1, d2)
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
