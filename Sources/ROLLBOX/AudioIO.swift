import Foundation
import CoreAudio
import AudioToolbox
import AppKit

// Captures rekordbox's own sound with a Core Audio process tap (macOS 14.2+), mutes rekordbox's direct
// output on that device, runs it through the engine, and plays it back out of the same device.
// No virtual driver needed. Channels 1/2 (master) are processed, any other channels on that
// stream (the FLX4's headphone cue on 3/4) pass straight through.
final class AudioIO {
    enum State: Equatable { case waiting(String), running(device: String), failed(String) }
    private(set) var state: State = .waiting("Open rekordbox")
    private(set) var engine: Engine?
    var onEngine: ((Engine) -> Void)?

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var watched: [AudioObjectID] = []
    private let scratchL = UnsafeMutablePointer<Float>.allocate(capacity: 8192)
    private let scratchR = UnsafeMutablePointer<Float>.allocate(capacity: 8192)
    private let outL = UnsafeMutablePointer<Float>.allocate(capacity: 8192)
    private let outR = UnsafeMutablePointer<Float>.allocate(capacity: 8192)
    private let clickBuf = UnsafeMutablePointer<Float>.allocate(capacity: 8192)
    private var skipInputBuffers = 0

    // Call every couple of seconds: attaches when rekordbox starts playing audio, re-attaches if it changes device.
    func poll() {
        let procs = rekordboxProcesses()
        if procs.isEmpty { if case .running = state { stop() }; state = .waiting("Open rekordbox"); return }
        guard let dev = outputDevice(of: procs) else { state = .waiting("Play a track in rekordbox"); return }
        if case .running = state, procs == watched, dev.id == currentDevice { return }
        stop()
        do { try start(procs: procs, device: dev); watched = procs } catch { state = .failed("\(error)") }
    }
    private var currentDevice = AudioObjectID(kAudioObjectUnknown)

    private func start(procs: [AudioObjectID], device: (id: AudioObjectID, uid: String, name: String)) throws {
        let desc = CATapDescription(__processes: procs.map { NSNumber(value: $0) }, andDeviceUID: device.uid, withStream: 0)
        desc.name = "ROLLBOX"
        desc.isPrivate = true
        desc.muteBehavior = CATapMuteBehavior.muted // rekordbox is only heard through ROLLBOX while the tap exists
        var tap = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateProcessTap(desc, &tap), "Allow ROLLBOX to record system audio in System Settings > Privacy & Security")
        tapID = tap

        let aggUID = "rollbox-" + UUID().uuidString
        let dict: [String: Any] = [
            kAudioAggregateDeviceNameKey: "ROLLBOX",
            kAudioAggregateDeviceUIDKey: aggUID,
            kAudioAggregateDeviceMainSubDeviceKey: device.uid,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: device.uid]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: desc.uuid.uuidString]],
        ]
        var agg = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateAggregateDevice(dict as CFDictionary, &agg), "Could not open \(device.name)")
        aggID = agg
        skipInputBuffers = bufferCount(device.id, scope: kAudioObjectPropertyScopeInput)

        let rate: Float64 = (try? get(agg, kAudioDevicePropertyNominalSampleRate)) ?? 48000
        let eng = Engine(sampleRate: rate)
        engine = eng
        onEngine?(eng)

        var pid: AudioDeviceIOProcID?
        try check(AudioDeviceCreateIOProcIDWithBlock(&pid, agg, nil) { [unowned self] _, inData, _, outData, outTime in
            self.render(inData, outData, eng, outTime.pointee.mHostTime)
        }, "Audio start failed")
        procID = pid
        try check(AudioDeviceStart(agg, pid), "Audio start failed")
        currentDevice = device.id
        state = .running(device: device.name)
    }

    // audio thread
    private func render(_ inData: UnsafePointer<AudioBufferList>, _ outData: UnsafeMutablePointer<AudioBufferList>, _ eng: Engine, _ hostTime: UInt64) {
        let ins = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
        let outs = UnsafeMutableAudioBufferListPointer(outData)
        guard outs.count > 0, let outBuf = outs[0].mData?.assumingMemoryBound(to: Float.self) else { return }
        let och = Int(outs[0].mNumberChannels)
        let frames = min(8192, Int(outs[0].mDataByteSize) / (4 * max(1, och)))
        // the tap's buffer comes after the device's own inputs
        var tapBuf: UnsafeMutablePointer<Float>? = nil, tch = 0
        if ins.count > skipInputBuffers, let p = ins[skipInputBuffers].mData {
            tapBuf = p.assumingMemoryBound(to: Float.self); tch = Int(ins[skipInputBuffers].mNumberChannels)
        }
        let tapFrames = tapBuf == nil ? 0 : min(frames, Int(ins[skipInputBuffers].mDataByteSize) / (4 * max(1, tch)))
        for i in 0..<frames {
            if i < tapFrames, let t = tapBuf { scratchL[i] = t[i * tch]; scratchR[i] = tch > 1 ? t[i * tch + 1] : t[i * tch] }
            else { scratchL[i] = 0; scratchR[i] = 0 }
        }
        let phones = och >= 4 // the FLX4 has headphones on 3/4: the click goes there only
        eng.process(inL: scratchL, inR: scratchR, outL: outL, outR: outR, frames: frames, hostMicros: hostTime > 0 ? LinkClock.micros(hostTime: hostTime) : nil, clickOut: phones ? clickBuf : nil)
        for i in 0..<frames {
            outBuf[i * och] = outL[i]
            if och > 1 { outBuf[i * och + 1] = outR[i] }
            if och > 2, let t = tapBuf, i < tapFrames { for c in 2..<min(och, tch) { outBuf[i * och + c] = t[i * tch + c] } } // cue passes through
            if phones { outBuf[i * och + 2] += clickBuf[i]; outBuf[i * och + 3] += clickBuf[i] }
        }
    }

    func stop() {
        if let p = procID { AudioDeviceStop(aggID, p); AudioDeviceDestroyIOProcID(aggID, p); procID = nil }
        if aggID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggID); aggID = AudioObjectID(kAudioObjectUnknown) }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID); tapID = AudioObjectID(kAudioObjectUnknown) }
        watched = []; currentDevice = AudioObjectID(kAudioObjectUnknown); engine = nil
        state = .waiting("Open rekordbox")
    }

    // MARK: Core Audio lookups
    private func rekordboxProcesses() -> [AudioObjectID] {
        let list: [AudioObjectID] = (try? getArray(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList)) ?? []
        return list.filter { p in
            let bid: CFString? = try? get(p, kAudioProcessPropertyBundleID)
            let s = (bid as String?)?.lowercased() ?? ""
            return s.contains("rekordbox") || s.contains("pioneerdj")
        }.sorted()
    }
    private func outputDevice(of procs: [AudioObjectID]) -> (id: AudioObjectID, uid: String, name: String)? {
        var ids: [AudioObjectID] = []
        for p in procs { ids += (try? getArray(p, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput)) ?? [] }
        let devs = ids.filter { bufferCount($0, scope: kAudioObjectPropertyScopeOutput) > 0 }.compactMap { id -> (AudioObjectID, String, String)? in
            guard let uid: CFString = try? get(id, kAudioDevicePropertyDeviceUID) else { return nil }
            let name: CFString = (try? get(id, kAudioObjectPropertyName)) ?? "Output" as CFString
            return (id, uid as String, name as String)
        }
        return devs.first { $0.2.range(of: "DDJ|FLX|XDJ", options: .regularExpression) != nil } ?? devs.first
    }
    private func bufferCount(_ dev: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(dev, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16); defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        return Int(raw.assumingMemoryBound(to: AudioBufferList.self).pointee.mNumberBuffers)
    }
    private func get<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) throws -> T {
        var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<T>.size)
        let p = UnsafeMutablePointer<T>.allocate(capacity: 1); defer { p.deallocate() }
        try check(AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, p), "property")
        return p.move()
    }
    private func getArray(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) throws -> [AudioObjectID] {
        var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        try check(AudioObjectGetPropertyDataSize(obj, &addr, 0, nil, &size), "property size")
        var arr = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        try check(AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &arr), "property")
        return arr
    }
    private func check(_ st: OSStatus, _ msg: String) throws { if st != noErr { throw NSError(domain: "ROLLBOX", code: Int(st), userInfo: [NSLocalizedDescriptionKey: msg]) } }
}
