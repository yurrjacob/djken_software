import Foundation
import ABLLink

// Ableton Link: shares one beat timeline with rekordbox (and any other Link app).
// When rekordbox is in the session, ROLLBOX takes its beats straight from it instead of guessing from the audio.
final class LinkClock {
    private let link: abl_link
    private let audioState: abl_link_session_state
    init() { link = abl_link_create(120); audioState = abl_link_create_session_state() }

    func enable(_ on: Bool) { abl_link_enable(link, on) }
    var peers: Int { Int(abl_link_num_peers(link)) }

    // audio thread: the beat (counted in bars of 4) and tempo at `ahead` microseconds from now
    @inline(__always) func now(ahead: Int64) -> (beat: Double, bpm: Double) {
        abl_link_capture_audio_session_state(link, audioState)
        let t = abl_link_clock_micros(link) + ahead
        return (abl_link_beat_at_time(audioState, t, 4), abl_link_tempo(audioState))
    }

    // audio thread: the beat and tempo at a given Link-clock time (microseconds)
    @inline(__always) func at(_ micros: Int64) -> (beat: Double, bpm: Double) {
        abl_link_capture_audio_session_state(link, audioState)
        return (abl_link_beat_at_time(audioState, micros, 4), abl_link_tempo(audioState))
    }
    static func micros(hostTime: UInt64) -> Int64 { // Link's clock on macOS is the host clock in microseconds
        var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb)
        return Int64(hostTime / 1000 * UInt64(tb.numer) / UInt64(tb.denom))
    }

    // app thread: change the shared tempo (rekordbox decks with LINK on follow it)
    func setTempo(_ bpm: Double) {
        let s = abl_link_create_session_state()
        abl_link_capture_app_session_state(link, s)
        abl_link_set_tempo(s, bpm, abl_link_clock_micros(link))
        abl_link_commit_app_session_state(link, s)
        abl_link_destroy_session_state(s)
    }
}
