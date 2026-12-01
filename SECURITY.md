# Security

## Supported versions

Only the latest release gets fixes.

## Reporting a vulnerability

Please report security problems privately through GitHub: open the repository's **Security** tab and choose
**Report a vulnerability**. Don't open a public issue for them.

Worth knowing when you look at the code:

- The optional virtual devices are a Core Audio HAL plug-in (`app/Driver/UR44Virtual.c`) that runs inside `coreaudiod`.
- Installing, updating and removing them from the app runs a fixed shell command with administrator rights
  (`app/Sources/UR44Mixer/VirtualDevices.swift`).
- The app talks to the UR44 over CoreMIDI and has no network access apart from the update check.
