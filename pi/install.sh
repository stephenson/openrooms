#!/bin/sh
set -eu

cd "$(dirname "$0")"
config="$HOME/.config/rooms"
app="$HOME/.local/share/rooms"
unit="$HOME/.config/systemd/user"
autostart="$HOME/.config/labwc/autostart"

if [ "$(id -u)" -eq 0 ]; then
    echo 'Run as the desktop user, not root.' >&2
    exit 1
fi

sudo apt-get update
sudo apt-get install -y alsa-utils v4l-utils openssl ffmpeg fonts-inter python3-aiohttp python3-ifaddr python3-numpy python3-pygame python3-qrcode python3-zeroconf \
    bluez pipewire-bin wireplumber libspa-0.2-bluetooth gstreamer1.0-pipewire gstreamer1.0-tools \
    python3-gst-1.0 gir1.2-gst-plugins-bad-1.0 gstreamer1.0-alsa gstreamer1.0-nice gstreamer1.0-libav \
    gstreamer1.0-plugins-base gstreamer1.0-plugins-good gstreamer1.0-plugins-bad gstreamer1.0-plugins-ugly

install -d -m 700 "$config"
umask 077
host="$(hostname -s).local"
if [ ! -e "$config/room.env" ]; then
    printf 'Room name: '
    read -r name
    case "$name" in
        ''|-*|*.*|*\\*|*[[:cntrl:]]*) echo 'Use a name without dots, backslashes or a leading dash.' >&2; exit 1 ;;
    esac
    if [ "$(printf '%s' "$name" | wc -c)" -gt 63 ]; then
        echo 'Room names must fit in 63 bytes for Bonjour.' >&2
        exit 1
    fi
    interface=$(LC_ALL=C nmcli -t -f DEVICE,TYPE,STATE device status 2>/dev/null | awk -F: '
        $2 == "wifi" && !first { first = $1 }
        $2 == "wifi" && $3 == "connected" { first = $1; exit }
        END { print first ? first : "wlan0" }')
    camera=/dev/video0
    for device in /dev/v4l/by-id/*-video-index0; do
        if [ -c "$device" ]; then
            camera=$device
            break
        fi
    done
    audio=$({ LC_ALL=C arecord -l; echo playback; LC_ALL=C aplay -l; } | awk '
        /^playback$/ { playback = 1 }
        /^card / && /, device [0-9]+:/ {
            card = $3
            sub(/^.*, device /, "")
            sub(/:.*/, "")
            device = "plughw:CARD=" card ",DEV=" $0
            if (!playback) capture[device] = 1
            else if (device in capture) { print device; exit }
        }')
    {
        printf 'NAME="%s"\n' "$(printf '%s' "$name" | sed 's/["\\]/\\&/g')"
        printf 'INTERFACE=%s\nCAMERA=%s\nAUDIO=%s\n' "$interface" "$camera" "${audio:-default}"
    } > "$config/room.env"
    echo "Review the detected settings in $config/room.env:"
    cat "$config/room.env"
elif [ ! -s "$config/room.env" ]; then
    echo "$config/room.env is empty. Configure it or remove it to run setup." >&2
    exit 1
fi

cert="$config/server.pem"
key="$config/server.key"
if [ ! -e "$cert" ] && [ ! -e "$key" ]; then
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -noenc -days 365 \
        -keyout "$key" -out "$cert" -subj "/CN=$host" -addext "subjectAltName=DNS:$host" \
        -addext 'basicConstraints=critical,CA:FALSE' -addext 'keyUsage=critical,digitalSignature' \
        -addext 'extendedKeyUsage=serverAuth'
elif [ ! -s "$cert" ] || [ ! -s "$key" ]; then
    echo "Provide both $cert and $key. Not replacing existing TLS files." >&2
    exit 1
fi
chmod 600 "$key"
subject=$(openssl x509 -in "$cert" -noout -subject_hash)
if [ "$subject" = "$(openssl x509 -in "$cert" -noout -issuer_hash)" ] &&
    openssl verify -check_ss_sig -CAfile "$cert" "$cert" >/dev/null 2>&1; then
    echo "On each Mac, copy only $cert from the Pi, never server.key."
    echo 'Run openssl x509 -in server.pem -noout -sha256 -fingerprint and compare with this Pi:'
    openssl x509 -in "$cert" -noout -sha256 -fingerprint
    echo 'Only if the fingerprints match, trust this certificate for this host:'
    echo "security add-trusted-cert -r trustRoot -p ssl -s $host -k ~/Library/Keychains/login.keychain-db server.pem"
fi
echo "Check the connection on each Mac after startup: curl https://$host:8443/status"
echo "Manage this room at https://$host:8443/admin"

admin="$config/admin.key"
if [ ! -e "$admin" ]; then
    python3 -c 'import secrets; print(secrets.token_urlsafe(32))' > "$admin"
    printf 'Save this new Rooms admin key securely (shown once): '
    cat "$admin"
elif [ ! -s "$admin" ]; then
    echo "$admin is empty. Restore it or remove it to generate a new key." >&2
    exit 1
fi
chmod 600 "$admin"

install -d "$app" "$unit" "$(dirname "$autostart")"
if [ -L "$app/rollback" ] || [ -L "$app/pending" ]; then
    echo 'An update is starting. Wait for the receiver to finish before reinstalling.' >&2
    exit 1
fi
slot=a
if [ "$(readlink "$app/current" || true)" = a ]; then slot=b; fi
install -d "$app/$slot"
install -m 644 activate.py "$app"
install -m 644 admin.py admin.html install.html display.py media.py receiver.py speakerphone.py updates.py wayland.py "$app/$slot"
if [ -f VERSION ]; then
    install -m 644 VERSION "$app/$slot"
else
    printf '0.0.0\n' > "$app/$slot/VERSION"
fi
rm -f "$app/pending" "$app/rollback" "$app/failed"
ln -sfnT "$slot" "$app/current"
ln -sfnT current/VERSION "$app/VERSION"
install -m 644 rooms.service "$unit"
systemctl --user daemon-reload
start='systemctl --user import-environment WAYLAND_DISPLAY XDG_RUNTIME_DIR && systemctl --user restart rooms.service'
if ! grep -Fqx "$start" "$autostart" 2>/dev/null; then
    printf '\n%s\n' "$start" >> "$autostart"
fi
if [ -n "${WAYLAND_DISPLAY:-}" ]; then
    systemctl --user import-environment WAYLAND_DISPLAY XDG_RUNTIME_DIR
    systemctl --user restart rooms.service
else
    echo 'Log into the labwc desktop to start Rooms.'
fi
