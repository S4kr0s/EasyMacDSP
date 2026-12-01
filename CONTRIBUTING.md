# Contributing

Thanks for helping. Bug reports, protocol findings and pull requests are welcome.

Protocol findings go into [`re/PROTOCOL.md`](re/PROTOCOL.md), the reference for everything the app sends and reads; say how you found them (which dspMixFx action, which messages).

## Before you start

- Open an issue first for anything bigger than a small fix, so we can agree on the approach.
- EasyMacDSP supports the original Steinberg UR44 only. Other UR models use a different protocol.
- Never send untested writes to a device you don't own: a wrong message can change its settings.

## Build and test

Requirements: an Apple Silicon Mac, Xcode 26 or later. A UR44 and the Yamaha Steinberg USB driver are only needed to talk to the device.

```sh
cd app
swift build
swift test
Scripts/check_strings.sh        # every shown string has a German translation
Scripts/build.sh                # dist/EasyMacDSP.app, ad-hoc signed
UR44_DEMO=Scripts/demo_state.hex dist/EasyMacDSP.app/Contents/MacOS/EasyMacDSP   # run without a device
```

## Pull requests

- Keep each pull request to one change, with a short description of what you tested and on which macOS version.
- New text in the interface needs a German entry in `app/Resources/de.lproj/Localizable.strings`.
- No new warnings; `swift test` passes.
- By contributing you agree that your contribution is licensed under GPL-3.0, like the rest of the project.
