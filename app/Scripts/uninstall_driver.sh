#!/bin/sh
# Removes the UR44Virtual audio plug-in and restarts the audio system. Needs an administrator password.
set -e
sudo rm -rf "/Library/Audio/Plug-Ins/HAL/UR44Virtual.driver"
sudo killall coreaudiod
echo "Removed."
