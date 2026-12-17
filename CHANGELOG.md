# Changelog

All notable changes to EasyMacDSP. Versions follow [Semantic Versioning](https://semver.org).

## 1.1.0

- Optimized audio routing with lock-free atomics, debounced defaults, hardened crash safety, and streamlined the HAL driver and app codebase.
- Updated `EasyKit` to 1.0.1 for lower idle CPU, smaller memory footprint, and deferred updater startup.

## 1.0.0

First public release, free and open source under GPL-3.0.

- Mixer for the Steinberg UR44: MIX 1 / MIX 2, inputs, DAW, master, phantom power, high-pass, polarity, stereo link.
- Channel strip, guitar amp and REV-X editors.
- Scenes, menu bar mini mixer, global hotkeys, automatic scenes, MIDI controller learn, URL commands.
- Per-app routing (Apps), live routing overview, Stream and Chat mixes.
- Optional virtual devices "UR44 Stream Mix" and "UR44 Chat Mix": in the installer, and installable, updatable and removable from Setup.
- English and German interface.
- Waits for the UR44 when none is connected, reconnects after unplugging, refuses other UR models, and never writes to the
  device before it has read a valid state from it. Shows a notice for untested firmware.
- Signed installer (.pkg) and automatic updates.
- Settings move over from earlier builds (`com.s4kr0s.EasyMacDSP`, `local.ur44mixer`) on first launch.
