#!/bin/sh
# Installs dist/UR44Virtual.driver system-wide and restarts coreaudiod (needs sudo).
set -e
cd "$(dirname "$0")/.."
[ -d dist/UR44Virtual.driver ] || { echo "Run Scripts/build_driver.sh first."; exit 1; }
DEST="/Library/Audio/Plug-Ins/HAL/UR44Virtual.driver"
sudo rm -rf "$DEST" && sudo cp -R dist/UR44Virtual.driver "$DEST" && sudo chown -R root:wheel "$DEST" && sudo killall coreaudiod
echo "Installed. 'UR44 Stream Mix' and 'UR44 Chat Mix' should now appear in Audio MIDI Setup."
