#!/bin/sh
# Kept for old habits: the build lives in Scripts/build.sh (see its header for --pkg and --release).
exec "$(dirname "$0")/build.sh" "$@"
