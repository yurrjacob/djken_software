<p align="center">
  <img src="icon/icon-1024.png" width="160" alt="ROLLBOX logo">
</p>

<h1 align="center">ROLLBOX</h1>
<p align="center"><b>by JKEN</b></p>
<p align="center">RMX-1000 style drum rolls and effects for rekordbox, played from an Akai LPD8. macOS 14.2 or newer.</p>

<p align="center"><a href="https://github.com/yurrjacob/rollbox/releases/latest"><b>Download the latest version</b></a></p>

---

## Install

1. Download `ROLLBOX.zip` from the latest release and unzip it.
2. Move ROLLBOX to your Applications folder.
3. First open only: macOS blocks apps from outside the App Store. In Terminal run
   `xattr -cr ~/Applications/ROLLBOX.app && open ~/Applications/ROLLBOX.app`
   (or `/Applications/...` if that is where you put it).

After that, ROLLBOX updates itself: when a new version is out, a bar appears at the top of the app.

## What it does

ROLLBOX listens to rekordbox directly (no BlackHole or extra drivers), adds the effects, and plays the result out of the same controller. Headphone cue passes straight through.

- **Drum rolls:** Kick, Snare, Clap or Hi-Hat, rolled at 1/1, 1/2, 1/4, 1/8 or 1/16, locked to the beat.
- **Build Up:** BPF Echo, Echo, Noise, Spiral Up, Reverb Up
- **Break Down:** HPF Echo, LPF Echo, Crush Echo, Spiral Down, Reverb Down
- **Release:** Back Spin, Release Echo, Vinyl Brake
- **Sync:** follows rekordbox's beat grid exactly through Ableton Link, or finds the beat by listening.
- **Record** your set with the effects, test beats, MIDI mapping for any controller, and a color picker.

## LPD8 layout

| Pads 5-8 | Effects (choose each one in the app) |
|---|---|
| **Pads 1-4** | **Drum rolls** |

Knobs: K1 drum sound, K2 pitch, K3 drum level, K4 filter, K5 FX level, K6 echo time, K7 feedback, K8 space.

Keyboard: Q W E R pick the drum, A S D F play rolls, Z X C V play effects, T taps the tempo.

## License

GPL-2.0-or-later (it includes Ableton Link). See [LICENSE](LICENSE).
