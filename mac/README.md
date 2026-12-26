# OpenRooms for Mac

Employees only need the [Mac installer](INSTALL.md) and macOS 15 or later. On the build machine only, install the official [GStreamer 1.28.10 macOS runtime and development packages](https://gstreamer.freedesktop.org/data/pkg/osx/1.28.10/). Both use `/Library/Frameworks/GStreamer.framework`.

## Build and install

Use Xcode 26.1 or newer with XcodeGen (`brew install xcodegen`). From the repository root, build the development package:

```sh
./build.sh mac
```

Use `dist/mac/OpenRooms-Test.pkg` on a test Mac. The packaging step copies the required plug-ins and their linked libraries into the app, so the intermediate Xcode build alone is incomplete. The test package cannot activate the camera extension. Configure [Apple signing](Camera/README.md) and use the signed release workflow for distribution.

Run `"/Applications/OpenRooms.app/Contents/MacOS/OpenRooms" --check-media` to check the embedded runtime. This prepares 1080p H.264 and 4K HEVC WebRTC offers with Opus and ICE candidates without capturing a screen or contacting a room. It does not measure sustained streaming performance.

| Mode | TV | Room devices |
| --- | --- | --- |
| Screen only | Selected window or display | Off |
| Devices only | Connection status | Camera, mic and speaker |
| Conference | Selected window or display | Camera, mic and speaker |

Select **OpenRooms Camera** and **OpenRooms Audio** as both microphone and speaker in the meeting app. Stop sharing or disconnect from the menu bar to release the room. The meeting itself is independent of the room session. If you restart Core Audio, reconnect before using the room again.

## GitHub signing setup

Configure [both Apple identifiers](Camera/README.md#sign-both-targets) and create Developer ID provisioning profiles for `dk.stephenson.openrooms` and `dk.stephenson.openrooms.camera` with team `WVGZDYAYU6`. Signed releases run on a GitHub-hosted Mac that imports the identities into a temporary keychain and deletes it afterwards. Configure the `release` environment under **Settings → Environments** before adding secrets:

1. Under **Deployment branches and tags**, choose **Selected branches and tags** and add only `main`. Add no tag rules.
2. Leave **Required reviewers** off. Starting a versioned release from `main` starts signing without a separate approval. Anyone who can change workflows on `main` can use the signing credentials, so restrict write access to trusted maintainers.
3. Under **Settings → Actions → General**, keep workflows from fork pull requests off or require approval for them, and never send secrets to fork pull request workflows.

Add these secrets to the `release` environment only, never as repository secrets or repository files:

| Secret | Value |
| --- | --- |
| `CERTIFICATE_P12` | Base64 of one password-protected PKCS#12 export containing the Developer ID Application and Developer ID Installer certificates and their private keys for the same team |
| `CERTIFICATE_PASSWORD` | Password for the export |
| `APP_PROFILE`, `CAMERA_PROFILE` | Base64 of the respective `.provisionprofile` files |
| `APPLE_ID`, `APPLE_TEAM_ID` | Apple account email and matching developer team ID |
| `APPLE_APP_PASSWORD` | App-specific password for Apple notarization |
| `SPARKLE_PRIVATE_KEY` | Base64 of a dedicated 32-byte Sparkle Ed25519 seed. Keep the same key for every release. |

After running `./build.sh mac`, generate a dedicated key once on a trusted Mac. These commands keep the original in Keychain and remove the temporary export after upload:

```sh
(
  set -eu
  dir=$(mktemp -d)
  trap 'rm -rf "$dir"' EXIT
  mac/build/sparkle/bin/generate_keys --account openrooms
  mac/build/sparkle/bin/generate_keys --account openrooms -x "$dir/key"
  gh secret set SPARKLE_PRIVATE_KEY --repo stephenson/openrooms --env release < "$dir/key"
)
```

Back up the key securely. Losing it requires a manual reinstall for existing users. The build derives the public key, signs the stapled package and `appcast.xml`, and verifies both signatures. Sparkle reads the feed from the latest GitHub release and compares `CFBundleVersion` with the workflow run number. CI test builds use a disposable signing key and cannot accept production updates.

`APPLE_TEAM_ID` must be `WVGZDYAYU6`, and both identities must be issued to Mindful Software ApS. Use `base64 -i file | gh secret set SECRET_NAME --repo stephenson/openrooms --env release` from the Mac that holds the identities for each binary file. Set the other secrets through GitHub settings. Delete the export file after upload. Pull requests and test builds use the `mac-test` environment and receive none of these secrets. Launch a new [signed run](../README.md#download-the-installers) for each upgrade so the app and camera receive a higher build number. The workflow checks both CPU architectures and signatures, waits for Apple notarization and validates the stapled package before upload.
