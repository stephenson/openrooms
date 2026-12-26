# OpenRooms Audio for Mac

OpenRooms Audio is the virtual microphone and speaker for the wireless rooms pilot. A meeting app (Zoom, Teams, Meet in a browser) picks **OpenRooms Audio** as its microphone and speaker. The rooms Mac app moves that audio to and from the room over the network with `RoomAudio.swift`.

```
network ──receive()──▶ bridge output ──▶ OpenRooms Audio microphone ──▶ meeting app
network ◀─onPlayback── bridge input  ◀── OpenRooms Audio speaker    ◀── meeting app
```

## What gets installed

`RoomAudio.driver` is a Core Audio HAL plug-in that coreaudiod loads from `/Library/Audio/Plug-Ins/HAL`. It publishes two duplex devices, both fixed at 48 kHz, mono, native-endian Float32:

| Device | UID | Visible to apps |
|---|---|---|
| OpenRooms Audio | `dk.stephenson.openrooms.audio` | Yes |
| OpenRooms Audio Bridge | `dk.stephenson.openrooms.bridge` | No (hidden, found by UID) |

Audio only crosses between devices, never back into the same device. The bridge output feeds the OpenRooms Audio microphone, and the OpenRooms Audio speaker feeds the bridge input. A meeting app never hears its own playback, and the network never gets back what it sent.

Both devices share one clock, so the two directions never drift apart. Each input trails the opposite output by 512 frames (10.7 ms, reported as the input stream latency), so a late writer cycle does not cut holes in the audio. When either side stops writing, the other side reads exact zeros.

## Build, install, uninstall

Needs Xcode command line tools. Installing and uninstalling ask for an admin password because they write to `/Library` and restart coreaudiod, which interrupts all audio on the Mac for a second.

```sh
mac/Audio/scripts/build.sh
mac/Audio/scripts/install.sh
mac/Audio/scripts/check.sh
mac/Audio/scripts/uninstall.sh
```

`build.sh` signs ad hoc, which is enough for a Mac you build on. For pilot Macs, sign with a Developer ID and notarize:

```sh
SIGN_IDENTITY="Developer ID Application: Your Organization (TEAMID)" mac/Audio/scripts/build.sh
ditto -c -k --keepParent mac/Audio/build/RoomAudio.driver RoomAudio.zip
xcrun notarytool submit RoomAudio.zip --keychain-profile <profile> --wait
xcrun stapler staple mac/Audio/build/RoomAudio.driver
```

macOS may switch the system's default input and output to OpenRooms Audio right after install, as it does when headphones are plugged in. If the Mac goes quiet, pick the real speakers again in System Settings > Sound. Meeting apps should select OpenRooms Audio explicitly.

## Using RoomAudio.swift

Add `RoomAudio.swift` to the Mac app target. It needs a macOS 15 deployment target, because its realtime ring buffers use `Synchronization.Atomic`. It builds in Swift 5 and Swift 6 language modes and with default MainActor isolation.

```swift
let audio = RoomAudio()
try audio.start { pcm in
    encoder.encode(pcm)
}
audio.receive(decodedPCM)
audio.stop()
```

- Both directions carry raw 48 kHz mono native-endian Float32 PCM, 4 bytes per frame.
- `onPlayback` runs on a private serial queue every 10 ms with what the meeting app played since the last call, usually 480 frames. It never runs on the realtime thread, so it can encode or send. It keeps delivering silence while nothing plays, so the stream stays continuous.
- `onPlayback` is `@Sendable`. Without that, Swift 6 treats a closure written in MainActor code as main-actor isolated and traps when it runs on the playback queue. Hop to the main actor yourself if the closure touches UI state.
- `receive(_:)` takes any number of frames from any thread. It buffers 40 ms before playing so network jitter does not cause gaps. Each underrun plays silence, adds 20 ms to the buffer (up to 150 ms) and refills it, and every 10 s without an underrun takes 10 ms back off. When more than 150 ms beyond that buffer queues up, it drops the oldest audio to keep latency down.
- `start` throws `RoomAudio.Failure.bridgeNotInstalled` when the driver is missing. After `stop()` returns, `onPlayback` is not called again, and the meeting app hears silence.
- Reading the bridge input counts as microphone use. The app needs `NSMicrophoneUsageDescription`, and when sandboxed, the `com.apple.security.device.audio-input` entitlement. Without permission macOS feeds the bridge input zeros and `onPlayback` gets silence.
- Restarting coreaudiod (for example by reinstalling the driver) stops a running `RoomAudio`. Call `stop()` and `start` again.

## What check.sh verifies

`check.sh` builds `Check/main.swift` with `RoomAudio.swift` and plays the meeting app's part through the public device. It sends a 440 Hz tone through `receive()` and plays a 1 kHz tone to the OpenRooms Audio speaker, then checks:

- OpenRooms Audio is public and the bridge is hidden.
- The microphone gets 440 Hz at full level and none of the 1 kHz speaker tone.
- `onPlayback` gets 1 kHz at full level and none of the 440 Hz tone.
- Both clocks run at 48 kHz, with no dropouts and no sample-time jumps.
- The microphone goes silent when `receive()` stops and when `RoomAudio` stops.
- `onPlayback` keeps delivering silence at 48 kHz when nothing plays.
- The round trip, with `onPlayback` echoed back into `receive()`, stays under 150 ms.

The first run asks for microphone access for the terminal app. Without it every input reads zeros and the tone checks fail.
