# OpenRooms pilot

The meeting stays on the employee’s Mac. The Pi displays the shared window or screen, sends the USB camera and microphone to the Mac, and plays the audio routed to the virtual speaker. No meeting credentials, recording service or external media relay are involved. Start with one room on a trusted office network.

**Disconnect in OpenRooms before leaving.** Turning off the TV does not end capture. In conference mode the camera and microphone transmit to the paired Mac for the session, even if the meeting app is muted or closed. Use the physical mute or camera shutter for privacy. The Pi rejects a second host and resets on disconnect or after eight seconds without a heartbeat. When sharing a screen, eight seconds without a video frame also ends the session and clears the TV. The Mac repeats still frames so a stationary slide stays visible. Screen-only mode opens neither capture device.

## Install the Pi receiver with one command

On Raspberry Pi OS Desktop 64-bit (Trixie), open a terminal as the desktop user. After the first release, use this command for a public repository:

```sh
curl -fsSL https://github.com/stephenson/openrooms/releases/latest/download/install | bash
```

For a private repository, sign in with `gh auth login` using an account with read access, then run:

```sh
gh release download --repo stephenson/openrooms --pattern install --output - | bash
```

Enter the room name when prompted and save the admin key. The script installs dependencies with sudo. If you use SSH, allocate a terminal and log in to the Pi desktop after installation.

Before the first release, install the bootstrap version with `gh api 'repos/stephenson/openrooms/contents/install?ref=main' -H 'Accept: application/vnd.github.raw+json' | bash`. It starts at `0.0.0` and picks up the first stable release automatically.

## Automatic Pi updates

For a Pi installed before automatic updates, run the new installer once while the room is idle. It preserves settings, certificates and keys. While the repository is private, keep GitHub CLI signed in as the Pi desktop user with read access to OpenRooms. Use a dedicated account with access only to this repository. Public releases need no login.

The receiver checks GitHub hourly while idle. By default, it installs stable releases between **02:00 and 05:00 in the Pi’s local time**, after one full minute without a connection, device test or Bluetooth setup. In **Room settings → Software updates**, change the hours or turn off automatic installation and select **Save schedule**. The schedule can span midnight. Verify the Pi’s time zone with `timedatectl`.

**Check for updates** refreshes the version information. **Install now** bypasses the schedule and one-minute wait, even when automatic installation is off. If someone connects before the receiver is ready to restart, the manual install stops. Try again after the meeting.

The receiver checks the release asset’s SHA-256 digest against GitHub’s metadata and stages a separate copy. Only the receiver restarts. If the new version exits before serving HTTPS for 15 seconds, the next start restores the previous version and skips the failed release.

Check `journalctl --user -u rooms.service` for update failures. Updates install application files only. If a release requires new OS packages or a changed service definition, rerun its installer manually while idle.

## Download the installers

Download both files from the same [GitHub release](https://github.com/stephenson/openrooms/releases). Each release also includes the standalone Pi script `install` and `SHA256SUMS`.

- **OpenRooms-Pi-vX.Y.Z.tar.gz** includes the receiver, admin page, startup service and installer. Extract it in a new folder, then run `./pi/install.sh` as the desktop user. Check the installed version with `cat ~/.local/share/rooms/VERSION`.
- **OpenRooms-macOS-vX.Y.Z.pkg** includes the Mac app, its private media runtime, the virtual camera and the audio driver. Follow [Mac setup](mac/INSTALL.md) to enable the devices.

Complete [Apple signing setup](mac/README.md#github-signing-setup) once. In [Actions → Build and release](https://github.com/stephenson/openrooms/actions/workflows/ci.yml), choose **Run workflow** on `main` and enter a new version such as `1.2.3`. Let the workflow create the tag and release. A reviewer approves the `release` environment before signing starts. The workflow publishes only after both builds pass, a clean Mac installs the signed package and every uploaded file matches its checksum. If publishing fails, delete the incomplete draft before retrying.

Leave the version blank for a test build. Pull requests and pushes to main also produce test artifacts only. `OpenRooms-Mac-Test` cannot activate the camera extension.

For local builds, run `./build.sh pi` on Linux or `./build.sh mac` on a Mac with the [build prerequisites](mac/README.md). Outputs go under `dist/`.

## Set up one receiver

Use a Pi 5 (4 GB), active cooling, a dedicated 27 W supply, a 32 GB or larger microSD and micro-HDMI to HDMI. Select a USB webcam offering MJPEG at 1280×720, 30 fps and a full-duplex USB speakerphone with built-in echo cancellation. Use the speakerphone for both directions and mute the TV. Check the combined USB power draw and use a powered hub if needed.

1. Install Raspberry Pi OS **Desktop** 64-bit (Trixie) using Raspberry Pi Imager. Configure the Wi-Fi country, office Wi-Fi credentials and a unique hostname such as `rooms-cph`. Use a dedicated desktop account with labwc auto-login, disable screen blanking and set the display to 1920×1080. The installer needs sudo for packages only.
2. Use **5 GHz Wi-Fi** on both devices and test the signal in the final mounting position. Keep the Pi clear of the metal back of the TV. The office network must allow wireless clients to communicate on TCP 8443 and direct WebRTC UDP ports. Bonjour uses multicast UDP 5353. Keep guest networks isolated. Never expose the receiver to the internet.
3. Plug in the devices. Copy the `pi` directory to the Pi. From its parent directory run `./pi/install.sh` as the desktop user, **without sudo**. Enter a unique room name and save the admin key in a password manager. The installer detects Wi-Fi and devices and configures startup. Rerunning it keeps existing settings, certificates and keys. If you already have an office CA, provision the certificate as described below before running the installer.
4. Otherwise the installer creates a self-signed certificate valid for one year. Update the Pi before using the new Mac app so the TV shows the room ID. Replace the certificate before expiry. Never copy the private key, bypass browser warnings or disable TLS verification.
5. Open the printed URL, for example `https://rooms-cph.local:8443/admin`. Sign in with the admin key, select the devices and choose **Save and restart**. Renaming a room does not change its hostname. Device tests use the saved settings and show a notice on the TV. They check capture and playback, not sound quality. The receiver refuses changes and tests during meetings. To rotate the key, remove `~/.config/rooms/admin.key` on the Pi and rerun the installer.

## Pair a Bluetooth speakerphone

Use a speakerphone with a hands-free profile (HFP or HSP). Music-only Bluetooth speakers cannot provide a microphone. Rerun `./pi/install.sh` on an idle Pi to install the Bluetooth and PipeWire packages. If Bluetooth was disabled, turn it on in the Pi desktop and reboot. Keep the desktop user logged in.

1. Put the speakerphone in pairing mode. In the admin page under **Bluetooth speakerphone**, choose **Scan**. Match the device name and address, then choose **Pair**. If the model needs a PIN or confirmation, pair it on the Pi desktop first, then scan again.
2. Wait for **Connected**. OpenRooms selects the hands-free profile for both directions immediately. Battery percentage appears only if the device reports it to BlueZ. Use **Test mic** and **Play tone**, then try a two-way call.
3. Check that the speakerphone reconnects after a reboot. During a test call, turn it off and on again. Screen sharing should continue while audio pauses. The microphone resumes automatically when the speakerphone reconnects, so disconnect OpenRooms to end capture.

The Pi remembers one speakerphone. While it is unavailable, new meetings can share a screen without room devices. OpenRooms does not switch to another microphone mid-call. **Forget** removes the Bluetooth pairing from the Pi and restores the saved wired settings. Scanning, pairing, forgetting and tests require the admin key and an idle room. For troubleshooting, run `bluetoothctl info <address>` and `wpctl status` as the desktop user. A Jabra Link USB adapter appears under wired devices if Linux recognizes it as a USB sound card.

## Mac installer QR code

For phones, set **Installer page URL** to a short HTTPS page trusted by employees’ phones and Macs. It goes directly into the public QR code, so use no secrets. This avoids requiring local certificate trust on phones. Use a company download page for the signed and notarized OpenRooms installer, including its audio driver and GStreamer prerequisites.

With the URL blank the QR opens `https://<hostname>.local:8443/install`. Both devices must be on the office network and trust the Pi certificate. Share the page from your phone to the Mac. Place your signed installer at `~/.config/rooms/OpenRooms.pkg` on the Pi to enable downloads. Anyone who can reach the receiver can download it. Until you supply it, the page shows setup instructions only. The Pi installer does not build or sign a Mac package.

## Manual configuration and troubleshooting

To identify the devices, check that the speakerphone card appears in both lists. Prefer persistent device names over USB enumeration order.

```sh
sudo apt-get install -y v4l-utils alsa-utils
ls -l /dev/v4l/by-id/
v4l2-ctl --device=/dev/video0 --list-formats-ext
arecord -l
aplay -l
install -d -m 700 ~/.config/rooms
```

The installer creates `~/.config/rooms/room.env`. Use `plughw` so ALSA can convert the app’s 48 kHz mono stream to the hardware format. The receiver waits for DHCP on the configured interface and the service restarts if its address changes. Use `ip -br addr` to check the interface name.

```ini
NAME=Copenhagen
INTERFACE=wlan0
CAMERA=/dev/video0
AUDIO=plughw:CARD=Speak,DEV=0
```

For an internal CA trusted by the Macs, generate the private key **on this Pi** before installation, submit only the CSR, and save the issued TLS server certificate and intermediate chain to `~/.config/rooms/server.pem`. Include the Pi’s `<hostname>.local` DNS name in the subject alternative names and any DNS fallback you plan to type manually. Verify dates, server authentication usage and hostname. Never distribute the CA private key to a Pi.

```sh
host="$(hostname -s).local"
openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -noenc \
  -keyout ~/.config/rooms/server.key -out ~/.config/rooms/server.csr \
  -subj "/CN=$host" -addext "subjectAltName=DNS:$host"
```

After reboot the TV should show a six-digit code that changes every two minutes. To diagnose startup, use `journalctl --user -u rooms.service -b`. After a manual config change, run `systemctl --user restart rooms.service`.

## Use the Mac

Follow [Mac setup](mac/INSTALL.md). For a self-signed receiver, compare the five groups on the Mac with the room ID on the TV before confirming. The app remembers the full SHA-256 certificate digest for that hostname and port. A replacement certificate requires a new comparison. This does not change Keychain or grant browser trust for the admin or download pages.

Select the room in the menu bar and enter the code on its TV. Five wrong attempts in a minute lock pairing for up to a minute. In conference mode select the room camera, microphone **and** speaker in the meeting app. Sharing on the TV does not automatically share with remote participants.

## Try higher resolution

The defaults are up to 1080p30 screen and 720p30 camera. Test the two upgrades independently before enabling both. The 4K path prioritizes readable slides and code over smooth motion. The Pi 5 decodes H.264 in software and the higher rates have not been validated on Pi hardware or office Wi-Fi.

- To try up to 3840×2160, set the Pi desktop and TV input to native 4K without desktop scaling. Choose 4K under Screen sharing in the admin page and save. The updated Mac app reads this setting on connection. Both modes target 30 fps during motion. Sources above 1080p use 18 Mbps instead of 6 Mbps. Smaller windows stay at their source resolution.
- For a webcam that advertises MJPEG at 1920×1080 and 30 fps, add `CAMERA_SIZE=1920x1080` to `room.env` on the Pi and restart the user service. Remove that setting and restart to revert. The Mac always publishes a 1080p virtual camera, scaling lower-resolution input. Your meeting service may send a lower resolution to attendees.

With 4K enabled, the Pi tests its `v4l2slh265dec` hardware decoder at startup by decoding a red 4K frame and checking the RGB result. Use an up-to-date Raspberry Pi OS Trixie image with its GStreamer packages. From a Mac that trusts the room certificate, run `curl https://rooms-cph.local:8443/status` with your hostname. `"hevc":true` means the decoder check passed. It does not measure sustained frame rate.

Rerun `pi/install.sh` on an idle Pi. For sources above 1080p, the HEVC-capable Mac app uses VideoToolbox HEVC when the Pi passes the check and the Mac has the required plugins. Otherwise it uses H.264. The camera always uses H.264.

On Wayland, the receiver also sends a black 4K test frame directly from the decoder to `waylandsink` using DMA-BUF. Check `journalctl --user -u rooms.service -b | grep 'HEVC output'` on the Pi. `Wayland DMA-BUF` means the sink accepted the frame without a Python frame copy or CPU RGB conversion. The compositor may still copy or scale the image. `RGB` means the receiver kept the pygame renderer. Conference mode reserves a strip above direct video for the camera and microphone indicator.

If direct rendering reports an error during a meeting, reconnect with the new pairing code. The receiver uses RGB rendering until restart. If the HEVC decoder fails on the RGB path, the next connection uses H.264. If playback is slow, return to 1080p in the admin page. Before rolling out 4K, test a moving desktop with the camera and audio running, switch window sizes, and confirm that disconnect clears the screen.

## How OpenRooms handles weak Wi-Fi

Both ends buffer up to 80 ms of packet jitter and use Opus with 20 ms frames, in-band error correction and loss concealment. Concealment estimates missing sound. It cannot guarantee that every word survives an outage.

The Pi samples incoming packet loss on each heartbeat. At 1.5%, 4% and 8% loss, it asks the Mac to limit screen sharing to 1080p15, 720p10 and 540p5 respectively. The camera limits are 720p24, 480p15 and 360p5. After three lower-loss samples, OpenRooms restores one step at a time. Loss only on the path from the Pi to the Mac does not trigger these limits.

## Optional Sentry error reports

Reporting is off by default on each device. Turn **Help improve OpenRooms by sharing error reports** on or off in the Mac menu or in **Room settings → Error reports** on the Pi. The Mac applies the change immediately. On the Pi, choose **Save and restart** while the room is idle. Your Mac preference does not change the room's setting.

The switch is unavailable without a Sentry project. This build has no shared destination yet. To configure your own project, including a self-hosted one, use its public HTTPS DSN, never an API token. Setting a DSN alone does not enable reporting.

The Mac app reports crashes and connection, media and camera activation failures. The receiver reports unhandled Python exceptions, logged exceptions, media errors and failed update attempts. Reports can include the OpenRooms version, error type, operation, numeric codes, stack frames and binary identifiers. The server can see the sender's IP address. OpenRooms does not attach meeting media, screenshots, room names, pairing codes, request bodies or raw logs. The camera extension and audio driver do not run Sentry.

- Mac: quit OpenRooms, run `defaults write dk.stephenson.openrooms SentryDSN -string 'YOUR_HTTPS_DSN'` and reopen the app.
- Pi: the installer includes `python3-sentry-sdk`. If you upgraded through automatic updates, install it with `sudo apt-get install python3-sentry-sdk`. Run `systemctl --user edit rooms.service` and add the following lines. Restart with `systemctl --user restart rooms.service` while the room is idle.

```ini
[Service]
Environment="OPENROOMS_SENTRY_DSN=YOUR_HTTPS_DSN"
```

## Verify before expanding

Run `sudo apt-get install -y python3-pytest python3-pytest-asyncio python3-trustme python3-aiortc python3-av python3-sentry-sdk` and `/usr/bin/python3 -m pytest -q pi` from this directory on the receiver. The tests use synthetic devices and an independent aiortc client to exercise HTTPS pairing, simultaneous WebRTC streams with different colors and tones in each direction, packet loss and recovery, screen-only and camera-only video modes, exclusive ownership, expiry and release.

For the physical pilot, check the following with a remote participant:

- Try an incorrect code and a second Mac. Neither should get any room media. Check that a new code appears on release and that the first Mac cannot resume capture without pairing.
- Present a window with no audio hardware connected. Verify that only the selected window appears and that camera and mic indicators stay off.
- Make a one-hour call with screen sharing. Check small text, lip sync, overlapping speech, echo and drift. Compare latency to the same USB devices directly attached to the Mac. Check Pi throttling with `vcgencmd get_throttled`.
- Disconnect, lock the Mac, sleep it and interrupt Wi-Fi in separate calls. Check the camera light, mic, TV and previous Mac every time. Confirm release before admitting the next person.
- Test the actual employee versions of Meet, Zoom and Teams, including leaving the office and switching back to laptop devices. Only then replicate the installation with a new hostname, certificate and room name for each Pi.
