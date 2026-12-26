#!/bin/zsh
set -euo pipefail

audio_dir=${0:A:h:h}
bundle=${1:-$audio_dir/build/RoomAudio.driver}
destination=/Library/Audio/Plug-Ins/HAL/RoomAudio.driver

if [[ ! -d $bundle ]]; then
  bundle=$("$audio_dir/scripts/build.sh" | tail -n 1)
fi

sudo rm -rf "$destination"
sudo cp -R "$bundle" "$destination"
sudo chown -R root:wheel "$destination"
sudo killall -9 coreaudiod 2>/dev/null || true

for _ in {1..20}; do
  if system_profiler SPAudioDataType 2>/dev/null | grep -q "OpenRooms Audio:"; then
    echo "OpenRooms Audio installed"
    exit 0
  fi
  sleep 1
done

echo "OpenRooms Audio did not appear after restarting Core Audio" >&2
exit 1
