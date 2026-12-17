#!/bin/sh
# Removes UR44Virtual.driver and restarts coreaudiod (needs sudo).
set -e
sudo rm -rf "/Library/Audio/Plug-Ins/HAL/UR44Virtual.driver" && sudo killall coreaudiod && echo "Removed."
