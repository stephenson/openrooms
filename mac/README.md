# Phone Rooms for Mac

Use macOS 15 or later. Install the official [GStreamer 1.28.10 macOS runtime](https://gstreamer.freedesktop.org/data/pkg/osx/1.28.10/) on each Mac. Install the development package from the same page on the build machine as well. Both use `/Library/Frameworks/GStreamer.framework`. The Homebrew version lacks the required `nicesrc` plugin out of the box.

## Build and install

Use Xcode 26.1 or newer with XcodeGen (`brew install xcodegen`). Set `PHONE_ROOMS_TEAM_ID` to the Apple team ID before generating the project. Configure the [app and camera signing capabilities](Camera/README.md) first.

```sh
cd mac
xcodegen generate
xcodebuild -project PhoneRooms.xcodeproj -scheme PhoneRooms -configuration Release -derivedDataPath build build
```

For compile checks only, append `CODE_SIGNING_ALLOWED=NO`. An unsigned build cannot activate the extension. For employee distribution, sign and notarize the app and driver before deployment. This pilot uses the external GStreamer runtime and disables library validation in the host so its plugins load. Use managed Macs with trusted plugins only.

1. Install the [Room Audio HAL plug-in](Audio/README.md). Installation restarts Core Audio. Check that your normal Mac speakers and microphone remain the system defaults.
2. Copy `build/Build/Products/Release/Phone Rooms.app` to `/Applications`, open it and [approve the camera](Camera/README.md).
3. Allow local network and microphone access. The app reads playback from an audio bridge that macOS treats as a microphone. Trust the office CA for the [room certificate](../README.md).
4. Click the rectangles icon in the menu bar. Select the room or enter its certificate hostname and type the six-digit code. Choose a mode. If sharing, select the window or display in the macOS picker.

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
