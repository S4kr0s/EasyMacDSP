# Uninstalling EasyMacDSP

## The virtual devices

If you installed "UR44 Stream Mix" and "UR44 Chat Mix", remove them first: open EasyMacDSP, go to **Setup > Virtual devices**
and click **Remove…**. macOS asks for an administrator password and restarts the audio system, so sound drops for a moment.

Without the app, run this in Terminal:

```sh
sudo rm -rf /Library/Audio/Plug-Ins/HAL/UR44Virtual.driver
sudo pkgutil --forget de.sakros.EasyMacDSP.UR44Virtual
sudo killall coreaudiod
```

## The app

1. Quit EasyMacDSP (menu bar icon > Quit).
2. Move `/Applications/EasyMacDSP.app` to the Trash.
3. Optional: remove its settings and saved scenes:

```sh
rm -rf ~/Library/Application\ Support/EasyMacDSP
defaults delete de.sakros.EasyMacDSP
```

```sh
sudo pkgutil --forget de.sakros.EasyMacDSP.app
```

4. Optional: in **System Settings > Privacy & Security**, remove EasyMacDSP from Microphone and Screen & System Audio Recording.

If you used it as a login item, macOS removes that entry when the app is gone.
