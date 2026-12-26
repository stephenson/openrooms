# Phone Rooms for Mac

Employees only need the [Mac installer](INSTALL.md) and macOS 15 or later. On the build machine only, install the official [GStreamer 1.28.10 macOS runtime and development packages](https://gstreamer.freedesktop.org/data/pkg/osx/1.28.10/). Both use `/Library/Frameworks/GStreamer.framework`.

## Build and install

Use Xcode 26.1 or newer with XcodeGen (`brew install xcodegen`). From the repository root, build the development package:

```sh
./build.sh mac
```

Use `dist/mac/PhoneRooms-Test.pkg` on a test Mac. The packaging step copies the required plug-ins and their linked libraries into the app, so the intermediate Xcode build alone is incomplete. The test package cannot activate the camera extension. Configure [Apple signing](Camera/README.md) and use the signed release workflow for distribution.

Run `"/Applications/Phone Rooms.app/Contents/MacOS/Phone Rooms" --check-media` to check the embedded runtime. This prepares 1080p H.264 and 4K HEVC WebRTC offers with Opus and ICE candidates without capturing a screen or contacting a room. It does not measure sustained streaming performance.

| Mode | TV | Room devices |
| --- | --- | --- |
| Screen only | Selected window or display | Off |
| Devices only | Connection status | Camera, mic and speaker |
| Conference | Selected window or display | Camera, mic and speaker |

Select **Phone.inc Room Camera** and **Room Audio** as both microphone and speaker in the meeting app. Stop sharing or disconnect from the menu bar to release the room. The meeting itself is independent of the room session. If you restart Core Audio, reconnect before using the room again.

## GitHub signing setup

Configure [both Apple identifiers](Camera/README.md#sign-both-targets) and create Developer ID provisioning profiles for the app and camera extension. In GitHub, create a `release` environment restricted to the `main` branch. Require approval for releases where available. Add these environment secrets, never to the repository files:

| Secret | Value |
| --- | --- |
| `CERTIFICATE_P12` | Base64 of one password-protected PKCS#12 export containing the Developer ID Application and Developer ID Installer certificates and their private keys for the same team |
| `CERTIFICATE_PASSWORD` | Password for the export |
| `APP_PROFILE`, `CAMERA_PROFILE` | Base64 of the respective `.provisionprofile` files |
| `APPLE_ID`, `APPLE_TEAM_ID` | Apple account email and matching developer team ID |
| `APPLE_APP_PASSWORD` | App-specific password for Apple notarization |

Use `base64 -i file | gh secret set SECRET_NAME --repo stephenson/openrooms --env release` from a trusted Mac with GitHub CLI access for each binary file. Set the other secrets through GitHub settings. Launch a new [signed run](../README.md#download-the-installers) for each upgrade so the app and camera receive a higher build number. The workflow checks both CPU architectures and signatures, waits for Apple notarization and validates the stapled package before upload.
