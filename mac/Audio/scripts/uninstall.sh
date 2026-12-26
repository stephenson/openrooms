#!/bin/zsh
set -euo pipefail

sudo rm -rf /Library/Audio/Plug-Ins/HAL/RoomAudio.driver
sudo killall -9 coreaudiod 2>/dev/null || true
echo "OpenRooms Audio removed"
