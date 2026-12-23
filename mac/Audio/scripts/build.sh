#!/bin/zsh
set -euo pipefail

audio_dir=${0:A:h:h}
build_dir=${BUILD_DIR:-$audio_dir/build}
bundle=$build_dir/RoomAudio.driver
identity=${SIGN_IDENTITY:--}

rm -rf "$bundle"
mkdir -p "$bundle/Contents/MacOS"
cp "$audio_dir/Driver/Info.plist" "$bundle/Contents/Info.plist"
if [[ -n ${RELEASE_VERSION:-} ]]; then
  plutil -replace CFBundleShortVersionString -string "$RELEASE_VERSION" "$bundle/Contents/Info.plist"
  plutil -replace CFBundleVersion -string "${GITHUB_RUN_NUMBER:-1}" "$bundle/Contents/Info.plist"
fi

xcrun clang -std=c11 -O2 -Wall -Wextra -Werror \
  -arch arm64 -arch x86_64 -mmacosx-version-min=12.0 \
  -bundle -framework CoreAudio -framework CoreFoundation \
  -o "$bundle/Contents/MacOS/RoomAudio" "$audio_dir/Driver/RoomAudioDriver.c"

if [[ $identity == - ]]; then
  codesign --force --sign - "$bundle"
else
  codesign --force --options runtime --timestamp --sign "$identity" "$bundle"
fi

echo "$bundle"
