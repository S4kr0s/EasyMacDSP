![EasyMacDSP banner](docs/images/banner.jpg)

# EasyMacDSP

A native Apple Silicon mixer for the Steinberg UR44 — a lightweight, unofficial replacement for Steinberg's dspMixFx UR44.

> **Unofficial project:** EasyMacDSP is not affiliated with, endorsed by, or supported by Steinberg or Yamaha. UR44 and dspMixFx are trademarks of Steinberg Media Technologies GmbH and/or Yamaha Corporation, used only to name the hardware this app talks to. Use at your own risk.

If you still love your original Steinberg UR44 on an Apple Silicon Mac, you probably know how dated and clunky dspMixFx UR44 feels. EasyMacDSP talks to the UR44 over the same CoreMIDI control port the stock editor uses, giving you a native SwiftUI console, a menu bar mini mixer, and a visual routing view without the bloat.

![EasyMacDSP main mixer window showing inputs 1 to 6, DAW and MIX 1 faders, REV-X return, and the channel strip editor](docs/images/1-mixer.jpg)

## What it does

- **Two hardware mixes (MIX 1 & MIX 2):** level, pan/balance, mute, solo, and reverb send per input, plus DAW and master strips with live LED meters.
- **Input controls & channel strips:** +48V phantom power (with confirmation), high-pass filter, polarity invert, stereo link, compressor with side-chain filter, 3-band EQ with response curve, Sweet Spot morph, drive, total gain, and insert on/off and position (MON / MON+REC).
- **Menu bar panel:** adjust MIX 1 master and computer volume, watch the master meter, toggle Mic live/muted, Dim (−20 dB), or Loopback, and recall scenes without opening the main window.

![Menu bar panel with MIX 1 master and computer knobs, meter, and Mic, Dim, and Loopback buttons](docs/images/2-menu-bar.jpg)

- **Guitar Amp:** full controls for the Clean, Crunch, Lead, and Drive amp models (including speaker, speaker air, and mic position), assignable to any mono input.

![Guitar Amp tab showing Clean, Crunch, Lead, and Drive amp models and knobs](docs/images/3-guitar-amp.jpg)

- **REV-X reverb:** Hall, Room, and Plate algorithms with time, initial delay, decay, room size, diffusion, tone shaping, and separate returns to MIX 1 and MIX 2.

![Reverb tab showing REV-X Hall, Room, and Plate controls and mix returns](docs/images/4-reverb.jpg)

- **Live routing view:** a signal-flow diagram of how your inputs and computer channels feed MIX 1, MIX 2, REV-X, and physical outputs — click **PHONES 2** to switch its source or **TO COMPUTER** to toggle loopback.

![Routing tab showing the live signal flow from inputs and computer channels to mixes, reverb, and outputs](docs/images/5-routing.jpg)

- **Adjustable UI scale:** zoom the console in or out from the toolbar to fit your display.
- **Scenes & automation:** save and recall scenes as local JSON files (phantom power is never changed on recall), trigger scenes automatically when specific apps open or quit, bind global hotkeys (off by default), map MIDI CC controllers with MIDI Learn, or control the mixer from Shortcuts and Stream Deck via `easymacdsp://` URLs.
- **Per-app routing & stream mixes:** route individual apps to Mix 1, Mix 2, or the reverb bus, or build separate Stream and Chat mixes for OBS and calls using the optional **UR44 Stream Mix** and **UR44 Chat Mix** virtual audio devices (or BlackHole).
- **English and German interface.**

## Download & install

1. Download `EasyMacDSP-1.0.0.pkg` from the [latest GitHub release](https://github.com/S4kr0s/EasyMacDSP/releases/latest).
2. Open the installer package and follow the prompts (macOS asks for your administrator password once). Both the app and installer are signed with an Apple Developer ID and notarized, so they open without Gatekeeper warnings.
3. The optional **UR44 Stream Mix** and **UR44 Chat Mix** virtual audio devices are included in the installer. If you don't need them, click **Customize** in the installer and untick them — you can always install, update, or remove them later in **Setup > Virtual devices**. Without them, stream mixes can use a loopback driver such as BlackHole.
4. **First launch:** make sure Steinberg's dspMixFx UR44 is completely quit, plug in and switch on your UR44, and open EasyMacDSP.

**macOS permissions:** basic mixer control needs no special permissions. If you route an app in the **Apps** tab, macOS asks once for **System Audio Recording** permission so EasyMacDSP can capture that app's sound. If you use the **Stream** tab, macOS asks once for **Microphone** permission so it can read the UR44's inputs into your stream or chat mix.

To uninstall EasyMacDSP (including the optional virtual devices), see [docs/UNINSTALL.md](docs/UNINSTALL.md).

## Requirements

- macOS 15 (Sequoia) or later on an Apple Silicon Mac
- An **original Steinberg UR44** (other UR models use a different protocol and are not supported)
- The **Yamaha Steinberg USB Driver** installed (it provides the CoreMIDI control port)
- Steinberg's **dspMixFx UR44** quit before starting EasyMacDSP (only one editor can control the device at a time)

## Updates

Updates are built in. EasyMacDSP checks GitHub Releases (via Sparkle) and notifies you when a new version is available. You can also check manually at any time from **EasyMacDSP > Check for Updates…**.

## FAQ & troubleshooting

**EasyMacDSP says "No UR44 connected".**
Check that the UR44 is plugged in and powered on, the Yamaha Steinberg USB Driver is installed, and dspMixFx UR44 is not running in the background. EasyMacDSP connects automatically once the control port is free.

**Does it work with other Steinberg UR interfaces?**
No — only the original Steinberg UR44. Other UR models use a different control protocol. EasyMacDSP detects unsupported models and will not send anything to them.

**Why can't I put the Guitar Amp on an input?**
The UR44 only accepts the guitar amp on a mono (unlinked) input. Click **Stereo** above that input pair to unlink it first.

**Can I import `.ur44` files or use the UR44's built-in scene memory?**
No. EasyMacDSP stores its own scenes as JSON files in `~/Library/Application Support/EasyMacDSP/Scenes`. Recalling a scene only sends changed parameters and never touches +48V phantom power.

**Are there any known limitations?**
A few: MORPH interpolates linearly between the channel strip's nine stored points; the MON / MON+REC insert labels and a few parameter display tables are inferred; and MIDI Learn handles Control Change (CC) messages only (no notes or motorized fader feedback).

**How do I report a bug?**
Use **Help > Copy Diagnostics** in the menu bar to copy your connection, firmware, and driver status, and attach it to a [GitHub issue](https://github.com/S4kr0s/EasyMacDSP/issues).

## Building from source

Requires an Apple Silicon Mac and Xcode 26 or later. A connected UR44 is only needed to talk to the hardware.

```sh
cd app
Scripts/build.sh                # builds dist/EasyMacDSP.app (ad-hoc signed)
open dist/EasyMacDSP.app
```

To run the tests or try the UI without a UR44 attached:

```sh
cd app
swift test
UR44_DEMO=Scripts/demo_state.hex dist/EasyMacDSP.app/Contents/MacOS/EasyMacDSP
```

Pass `--pkg` to `Scripts/build.sh` to build a local unsigned installer package. See [app/README.md](app/README.md) for project layout and extra developer notes.

## Protocol & contributing

The UR44 control protocol was worked out by observing dspMixFx traffic over CoreMIDI for interoperability and is documented in [re/PROTOCOL.md](re/PROTOCOL.md). Bug reports, protocol findings, and pull requests are welcome — see [CONTRIBUTING.md](CONTRIBUTING.md) before opening a PR.

## Privacy

No telemetry, no accounts, no analytics. The only network contact EasyMacDSP makes on its own is checking GitHub Releases for updates (without system profiling); your scenes and settings stay on your Mac.

## Credits, support & license

Made by [Sakros](https://sakros.de). Built with [EasyKit](https://github.com/S4kr0s/EasyKit) and [Sparkle](https://sparkle-project.org) — see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for details.

<!-- Support: add GitHub Sponsors and Ko-fi links here once they exist. -->

Licensed under **GPL-3.0** — see [LICENSE](LICENSE).

---

Part of the **Easy apps** by Sakros: [EasyMove](https://github.com/S4kr0s/EasyMove) · [EasyVolume](https://github.com/S4kr0s/EasyVolume) · [EasyDisplaySwitcher](https://github.com/S4kr0s/EasyDisplaySwitcher) · [EasyVirtualAudio](https://github.com/S4kr0s/EasyVirtualAudio) · [EasyMacDSP](https://github.com/S4kr0s/EasyMacDSP) · [EasyUnquarantine](https://github.com/S4kr0s/EasyUnquarantine) · [EasyLauncher](https://github.com/S4kr0s/EasyLauncher) · [EasyKit](https://github.com/S4kr0s/EasyKit)
