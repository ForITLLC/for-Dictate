#!/bin/bash
# Build and qualify this commit's DictateReplay executable for the shared Apple launcher.
#
#   /bin/bash scripts/forit-build-replay.sh OUTPUT
#
# OUTPUT is the only argument: an absolute, empty, private (0700) directory. On success it
# holds exactly one file, the executable thin arm64 Mach-O DictateReplay. On any failure
# the exit is non-zero, one line goes to standard error and OUTPUT stays empty.
# Environment: FORIT_SOURCE_COMMIT is this checkout's commit and FORIT_REPLAY_ANCHORS is
# the absolute path of the private anchors file whose digest forit/replay/anchors.sha256 pins.
# Run it before any signing keychain exists. It signs nothing.
set -euo pipefail
umask 077
[[ $# == 1 && $1 == /* ]] || { echo 'Expected one absolute output directory.' >&2; exit 64; }
case $0 in */*) scripts=${0%/*} ;; *) scripts=. ;; esac
exec /usr/bin/python3 -I -S -B "$scripts/forit-replay-builder.py" "$1"
