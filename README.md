![EasyMacDSP](docs/images/banner.jpg)

# EasyMacDSP

A native Apple Silicon mixer for the Steinberg UR44: a lightweight, unofficial replacement for
Steinberg's dspMixFx UR44.

> **Unofficial project:** EasyMacDSP is not affiliated with, endorsed by or supported by Steinberg or
> Yamaha. UR44 and dspMixFx are trademarks of Steinberg Media Technologies GmbH and/or Yamaha
> Corporation, used only to name the hardware this app talks to. Use at your own risk.

If you still love your original UR44 on an Apple Silicon Mac, you know how dated dspMixFx UR44 feels.
EasyMacDSP talks to the UR44 over the same CoreMIDI control port the stock editor uses and gives you a
native console, a menu bar mini mixer and a live routing view.

![The EasyMacDSP mixer: inputs 1 to 6, DAW and MIX 1 faders, the REV-X return and the channel strip editor](docs/images/1-mixer.jpg)

## Features

- **Both hardware mixes (MIX 1 and MIX 2)**: level, pan or balance, mute, solo and reverb send per
  input, plus DAW and master strips with live meters.
- **Inputs and channel strips**: +48V phantom power (with a confirmation), high-pass filter,
  polarity, stereo link, compressor with side-chain filter, 3-band EQ with its curve, Sweet Spot
  morph, drive, total gain, and the insert on/off and position (MON / MON+REC).
- **Guitar Amp**: the Clean, Crunch, Lead and Drive models with speaker, speaker air and mic
  position, on any mono input.
- **REV-X reverb**: Hall, Room and Plate with time, initial delay, decay, room size, diffusion, tone
  and separate returns to MIX 1 and MIX 2.
- **Live routing view**: how inputs and computer channels feed MIX 1, MIX 2, REV-X and the outputs.
  Click **PHONES 2** to change its source or **TO COMPUTER** to switch loopback.
- **Menu bar mini mixer**: MIX 1 master and computer volume, the master meter, Mic live/muted, Dim
  (−20 dB), Loopback and your scenes, without opening the main window.
- **Scenes and automation**: save scenes as local JSON files (recalling one never changes phantom
  power), recall scenes when apps open or quit, global hotkeys (off by default), MIDI Learn for CC
  controllers, and `easymacdsp://` URLs for Shortcuts and Stream Deck.
- **Apps and stream mixes**: send single apps to MIX 1, MIX 2 or the reverb, or build separate Stream
  and Chat mixes for OBS and calls with the optional **UR44 Stream Mix** and **UR44 Chat Mix** virtual
  devices.
- **Adjustable size**: zoom the console from the toolbar to fit your display.

![The Guitar Amp tab with the Clean, Crunch, Lead and Drive models](docs/images/2-guitar-amp.jpg)
*Guitar Amp on input 1.*

![The Reverb tab with REV-X Hall, Room and Plate controls and the returns to both mixes](docs/images/3-reverb.jpg)
*REV-X reverb with returns to MIX 1 and MIX 2.*

![The Routing tab: live signal flow from inputs and computer channels to the mixes, reverb and outputs](docs/images/4-routing.jpg)
*The routing view follows your current settings.*

![The menu bar mini mixer with MIX 1 master and computer knobs, the meter and the Mic, Dim and Loopback buttons](docs/images/5-menu-bar.jpg)
*The menu bar mini mixer.*

## Download & install

1. Download `EasyMacDSP-<version>.pkg` from the [latest release](https://github.com/S4kr0s/EasyMacDSP/releases/latest).
2. Open it and follow the steps; macOS asks for your administrator password once. The installer and
   the app are signed with an Apple Developer ID and notarized. The optional **virtual devices**
   (UR44 Stream Mix and UR44 Chat Mix) are selected by default. If you don't need them, click
   **Customize** and untick them; you can add, update or remove them later in **Setup → Virtual
   devices**.
3. **First launch:** quit dspMixFx UR44 completely, plug in and switch on the UR44, then open
   EasyMacDSP. The mixer itself needs no permissions. macOS asks once for:
   - **System Audio Recording** when you route an app in the **Apps** tab, or add apps to a stream
     in the **Stream** tab, so EasyMacDSP can capture that app's sound.
   - **Microphone** when you use the **Stream** tab, so it can read the UR44's inputs into your
     stream or chat mix.

### Requirements

- macOS 15 Sequoia or later, Apple Silicon
- **Supported hardware:** the original Steinberg **UR44** only. The UR44C, UR22C, UR-RT and other UR
  models use a different protocol; EasyMacDSP detects them and sends them nothing. Tested with UR44
  firmware V2.12 (other versions show a warning).
- The **Yamaha Steinberg USB Driver**, which provides the CoreMIDI control port (EasyMacDSP links to
  it when it's missing)
- dspMixFx UR44 must not be running: only one editor can control the UR44 at a time
- English and German

### Updates

EasyMacDSP updates itself with [Sparkle](https://sparkle-project.org). On the second launch it asks
once whether to check for updates automatically. **Check for Updates…** is in the **EasyMacDSP** menu;
automatic checks can be turned off in **Setup** (⌘,).

### Uninstall

See [docs/UNINSTALL.md](docs/UNINSTALL.md). It covers the app, the optional virtual devices and the
saved scenes.

## Privacy

EasyMacDSP has no accounts, analytics or telemetry. It talks to the UR44 over USB, and your scenes
and settings stay on your Mac.

It contacts only these servers:

| Server | When | Why |
| --- | --- | --- |
| `github.com` | Update check (can be turned off) | Reads `appcast.xml` from the latest release |
| `release-assets.githubusercontent.com` | When you install an update | Downloads the update |

Update checks send no system profile or identifier. Builds from source have no update feed and make
no network connections. Links to Yamaha's driver page open in your browser only when you click them.

## FAQ

### EasyMacDSP says "UR44 not connected".

Check that the UR44 is plugged in and on, the Yamaha Steinberg USB Driver is installed, and dspMixFx
UR44 isn't running in the background. EasyMacDSP connects once the control port is free.

### Does it work with other Steinberg UR interfaces?

No, only the original UR44. Other UR models use a different control protocol.

### Why can't I put the Guitar Amp on an input?

The UR44 only accepts the amp on a mono (unlinked) input. Click **Stereo** above the input pair to
unlink it first.

### Can I import `.ur44` files or use the UR44's scene memory?

No. EasyMacDSP keeps its own scenes as JSON files in
`~/Library/Application Support/EasyMacDSP/Scenes`. Recalling a scene sends only what changed and never
touches +48V phantom power.

### Are there known limits?

A few: MORPH interpolates linearly between the channel strip's nine stored points, the MON / MON+REC
insert labels and some value tables are inferred, and MIDI Learn handles Control Change (CC) messages
only.

### How do I report a bug?

**Help → Copy Diagnostics** copies the connection, firmware and driver state. Paste it into a
[GitHub issue](https://github.com/S4kr0s/EasyMacDSP/issues).

## Build from source

You need Xcode 26 or later (Swift 6). A UR44 is only needed to talk to the hardware.

```sh
cd app
Scripts/build.sh                 # builds dist/EasyMacDSP.app
Scripts/build.sh --pkg           # also an unsigned dist/EasyMacDSP-<version>.pkg
Scripts/build.sh --release       # Developer ID build: notarized pkg, zip and appcast
swift test                       # unit tests
swift run ur44check              # offline protocol checks
```

To try the interface without a UR44:

```sh
UR44_DEMO=Scripts/demo_state.hex dist/EasyMacDSP.app/Contents/MacOS/EasyMacDSP
```

[app/README.md](app/README.md) has the project layout and more developer notes.

## Contributing

Bug reports, protocol findings and pull requests are welcome. Open an
[issue](https://github.com/S4kr0s/EasyMacDSP/issues) or read [CONTRIBUTING.md](CONTRIBUTING.md) first.
For security issues see [SECURITY.md](SECURITY.md).
The UR44 control protocol was worked out by watching dspMixFx's CoreMIDI traffic, for
interoperability, and is documented in [re/PROTOCOL.md](re/PROTOCOL.md). If you own a UR44 with
different firmware, a report on how it behaves helps.

## Credits & license

Made by **Sakros** ([sakros.de](https://sakros.de)).
Built with [EasyKit](https://github.com/S4kr0s/EasyKit) and [Sparkle](https://sparkle-project.org); see
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

<!-- Support: add GitHub Sponsors and Ko-fi links here once they exist. -->

Licensed under the [GNU General Public License v3.0](LICENSE).

---

Part of the **Easy apps** by Sakros:
[EasyMove](https://github.com/S4kr0s/EasyMove) · [EasyVolume](https://github.com/S4kr0s/EasyVolume) · [EasyDisplaySwitcher](https://github.com/S4kr0s/EasyDisplaySwitcher) · [EasyVirtualAudio](https://github.com/S4kr0s/EasyVirtualAudio) · [EasyMacDSP](https://github.com/S4kr0s/EasyMacDSP) · [EasyUnquarantine](https://github.com/S4kr0s/EasyUnquarantine) · [EasyLauncher](https://github.com/S4kr0s/EasyLauncher) · [EasyKit](https://github.com/S4kr0s/EasyKit)
