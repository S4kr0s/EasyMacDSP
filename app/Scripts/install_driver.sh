#!/bin/sh
# Installs the UR44Virtual audio plug-in system-wide and restarts the audio system (sound drops for a second or two).
# Needs an administrator password. Undo with Scripts/uninstall_driver.sh.
set -e
cd "$(dirname "$0")/.."
[ -d dist/UR44Virtual.driver ] || { echo "Run Scripts/build_driver.sh first."; exit 1; }
DEST="/Library/Audio/Plug-Ins/HAL/UR44Virtual.driver"
sudo rm -rf "$DEST"
sudo cp -R dist/UR44Virtual.driver "$DEST"
sudo chown -R root:wheel "$DEST"
sudo killall coreaudiod
echo "Installed. 'UR44 Stream Mix' and 'UR44 Chat Mix' should now appear in Audio MIDI Setup."
