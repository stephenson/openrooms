#!/bin/zsh
set -euo pipefail

audio_dir=${0:A:h:h}
build_dir=${BUILD_DIR:-$audio_dir/build}
mkdir -p "$build_dir"

xcrun swiftc -O -swift-version 6 -target "$(uname -m)-apple-macos15.0" \
  -o "$build_dir/room-audio-check" "$audio_dir/RoomAudio.swift" "$audio_dir/Check/main.swift"
"$build_dir/room-audio-check"
