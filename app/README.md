# EasyMacDSP

Native Apple Silicon replacement for dspMixFx UR44 (SwiftUI, vector UI with adjustable scale).
Talks to the Steinberg UR44 over the same hidden CoreMIDI control port the stock editor uses.
Protocol notes: `../re/PROTOCOL.md`.

EasyMacDSP is an unofficial project. It is not affiliated with, endorsed by or supported by Steinberg or Yamaha.
UR44 and dspMixFx are names of Steinberg Media Technologies GmbH / Yamaha Corporation, used only to say which device this works with.

Free and open source under GPL-3.0 (`../LICENSE`). English and German interface.

**Privacy:** no telemetry, no accounts. The app's only network contact is the update check: it fetches
`appcast.xml` and update downloads from github.com (and GitHub's download host release-assets.githubusercontent.com), without
system profiling. The driver link on the no-device screen opens Yamaha's download page in your browser only when you click it, and the About window's "Made by Sakros" link opens sakros.de the same way; so do Help > EasyMacDSP on GitHub and About > Source Code on GitHub (github.com). Scenes and settings stay on this Mac.

## Install

Download `EasyMacDSP-<version>.pkg` from the GitHub Releases page and open it. The virtual devices are an optional
part of the installer (Customize); you can also install, update or remove them later in Setup.
To remove everything, see `../docs/UNINSTALL.md`.

## Build and run

```sh
Scripts/build.sh
```

```sh
open "dist/EasyMacDSP.app"
```

Needs the Yamaha Steinberg USB driver (it provides the control port) and macOS 15 or later on Apple Silicon
(tested on macOS 27). `Scripts/build.sh --pkg` also builds the installer; `--release` signs and notarizes (see the script's header).
Quit dspMixFx UR44 first: only one editor should control the device at a time.

## Features

- EasyKit hardware console with rotary knobs, LED meters, vertical faders and adjustable zoom
- MIX 1 / MIX 2: level, pan, mute, solo, reverb send per input; DAW level/balance/mute/solo; master level/balance/mute
- Per input: +48V (with confirmation), high-pass filter, polarity, stereo link
- Channel strip: insert on/off and position, compressor, side-chain filter, 3-band EQ with curve, drive, total gain, morph
- Guitar amp: all four models' parameters; put it on any mono (unlinked) input
- Reverb: all REV-X parameters with units, returns to both mixes
- Scenes: saved as JSON files by this app (`~/Library/Application Support/EasyMacDSP/Scenes`), recall sends only what differs; phantom power is never changed
- Menu bar mini mixer; global hotkeys (off by default, enable in Setup); automatic scenes when an app opens or quits
- Apps tab: per-app routing with process taps (send an app to Mix 1, Mix 2 or the reverb bus at its own volume); needs the
  one-time "System Audio Recording" permission; routes are remembered per app
- Routing tab: live signal-flow overview; click PHONES 2 or TO COMPUTER to switch source / loopback
- Stream tab: two separate mixes (Stream, Chat) of UR44 inputs and chosen apps, each sent to a virtual device for OBS / calls
- Optional virtual devices "UR44 Stream Mix" and "UR44 Chat Mix" (`Driver/`): in the installer, or Setup > Virtual devices
  (install, update, remove; asks for an administrator password). Without them the stream mixes use a loopback driver such as BlackHole
- MIDI controller learn (Setup): touch a control, press Learn, move a knob/fader/button on the controller
- URL commands for Shortcuts / Stream Deck / scripts, e.g. `open "easymacdsp://mic/toggle"`, `easymacdsp://scene/<name>`,
  `easymacdsp://loopback/on`, `easymacdsp://dim/toggle`, `easymacdsp://set/<ParamName>/<index>/<value>`. Existing `ur44mixer://` shortcuts still work.

## Known gaps and assumptions

- MORPH interpolates linearly between the strip's nine stored settings; dspMixFx's exact curve is unknown
- The two insert positions are labelled MON / MON+REC by inference
- Which display table belongs to which parameter is inferred, so a few value read-outs may be mislabelled
- The UR44's own scene memory and `.ur44` files are not supported
- Per-app routing has been built against the documented API but not yet heard or measured working
- MIDI learn handles control-change messages only (no notes, no feedback to motor faders or LEDs)

## Layout

- `Sources/UR44Kit` - protocol library (SysEx codec, state dump parser, CoreMIDI transport, session)
- `Sources/UR44Mixer` - the app
- `Sources/ur44check` - checks: `offline <traffic.log>` (a log you record with `../re/spy`; raw captures are not published), `live [seconds]` (read-only), `selftest` (guarded write test)
- `Scripts/gen_tables.py` - regenerates `Generated.swift` from `../re/analysis`

Development aids: `UR44_DEMO=Scripts/demo_state.hex` runs without a device; `UR44_SNAPSHOT=out.png`
renders the window to a PNG and quits.
