#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"
export RELEASE_VERSION=${RELEASE_VERSION:-1.0.0}
source Release/version.sh
case ${1:-} in
  pi)
    mkdir -p dist/pi
    sh -n pi/install.sh
    files=(pi/install.sh pi/rooms.service pi/admin.html pi/install.html pi/{activate,admin,display,media,receiver,speakerphone,updates,wayland}.py)
    cp "${files[@]}" dist/pi/
    printf '%s\n' "$RELEASE_VERSION" > dist/pi/VERSION
    files+=(pi/VERSION)
    tar -czf dist/pi/OpenRooms-Pi.tar.gz README.md -C dist "${files[@]}"
    tar -xOf dist/pi/OpenRooms-Pi.tar.gz pi/install.sh | cmp - pi/install.sh
    (cd dist && python3 ../installer/package.py "${files[@]}") > dist/install
    bash -n dist/install
    exit 0
    ;;
  mac|mac-release) ;;
  *) echo 'Usage: ./build.sh pi | mac | mac-release' >&2; exit 1 ;;
esac

out="$PWD/dist/$1"
mkdir -p "$out"
cd mac
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
version=${GITHUB_RUN_NUMBER:-1}
seed=${SPARKLE_PRIVATE_KEY:-}
unset SPARKLE_PRIVATE_KEY
public_key=''
if [[ -n $seed ]]; then
  public_key=$(swift -e 'import Foundation; import CryptoKit
    let seed = Data(base64Encoded: readLine()!)!
    print(try Curve25519.Signing.PrivateKey(rawRepresentation: seed).publicKey.rawRepresentation.base64EncodedString())' <<< "$seed")
fi
mkdir -p build/sparkle
curl -fsSL --retry 3 https://github.com/sparkle-project/Sparkle/releases/download/2.11.1/Sparkle-2.11.1.tar.xz -o "$work/sparkle.tar.xz"
echo "d1ab0b72bb04127d1bc3c530a65521a69399149c772d18937e4b5a18a73ade98  $work/sparkle.tar.xz" | shasum -a 256 -c -
tar xf "$work/sparkle.tar.xz" -C build/sparkle Sparkle.framework bin/sign_update bin/generate_keys

if [[ $1 == mac-release ]]; then
  : "${public_key:?Set SPARKLE_PRIVATE_KEY in the release environment}"
  : "${OPENROOMS_TEAM_ID:?}" "${APP_PROFILE_UUID:?}" "${CAMERA_PROFILE_UUID:?}"
  : "${SIGN_IDENTITY:?}" "${INSTALLER_IDENTITY:?}" "${NOTARY_PROFILE:?}"
  signing=(CODE_SIGN_STYLE=Manual "CODE_SIGN_IDENTITY=$SIGN_IDENTITY" "DEVELOPMENT_TEAM=$OPENROOMS_TEAM_ID"
           CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO
           "ROOM_APP_PROFILE=$APP_PROFILE_UUID" "ROOM_CAMERA_PROFILE=$CAMERA_PROFILE_UUID" OTHER_CODE_SIGN_FLAGS=--timestamp)
  package_signing=(--sign "$INSTALLER_IDENTITY" --timestamp)
  package=OpenRooms.pkg
else
  signing=(CODE_SIGNING_ALLOWED=NO)
  package=OpenRooms-Test.pkg
  export SIGN_IDENTITY=-
fi

xcodegen generate
xcodebuild -project OpenRooms.xcodeproj -scheme OpenRooms -configuration Release \
  -derivedDataPath build ARCHS='arm64 x86_64' ONLY_ACTIVE_ARCH=NO CURRENT_PROJECT_VERSION="$version" MARKETING_VERSION="$RELEASE_VERSION" \
  "SPARKLE_PUBLIC_KEY=$public_key" "${signing[@]}" build
Audio/scripts/build.sh
root="$work/root"
app="$root/Applications/OpenRooms.app"
camera="$app/Contents/Library/SystemExtensions/dk.stephenson.openrooms.camera.systemextension"
driver="$root/Library/Audio/Plug-Ins/HAL/RoomAudio.driver"
ditto 'build/Build/Products/Release/OpenRooms.app' "$app"
ditto Audio/build/RoomAudio.driver "$driver"
python3 bundle-media.py "$app"
framework="$app/Contents/Frameworks/Sparkle.framework"
sparkle="$framework/Versions/B"
for target in "$sparkle"/XPCServices/*.xpc "$sparkle/Autoupdate" "$sparkle/Updater.app" "$framework"; do
  codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$target"
done
[[ $(plutil -extract SUPublicEDKey raw "$app/Contents/Info.plist") == "$public_key" ]]
if [[ $1 == mac ]]; then
  codesign --force --sign - "$camera"
  codesign --force --sign - "$app"
else
  codesign --force --options runtime --timestamp --preserve-metadata=entitlements --sign "$SIGN_IDENTITY" "$app"
fi
codesign --verify --deep --strict "$app"
for bundle in "$app" "$camera" "$driver"; do
  codesign --verify --strict "$bundle"
  [[ $(plutil -extract CFBundleShortVersionString raw "$bundle/Contents/Info.plist") == "$RELEASE_VERSION" ]] || exit 1
  executable=$(plutil -extract CFBundleExecutable raw "$bundle/Contents/Info.plist")
  archs=$(lipo -archs "$bundle/Contents/MacOS/$executable")
  [[ $archs == 'x86_64 arm64' || $archs == 'arm64 x86_64' ]] || exit 1
done

pkgbuild --analyze --root "$root" "$work/components.plist"
python3 - "$work/components.plist" <<'PY'
import plistlib, sys
from pathlib import Path
path = Path(sys.argv[1])
components = plistlib.loads(path.read_bytes())
for component in components:
    component['BundleIsRelocatable'] = False
    component['BundleOverwriteAction'] = 'upgrade'
path.write_bytes(plistlib.dumps(components))
PY
pkgbuild --root "$root" --component-plist "$work/components.plist" --ownership recommended \
  --install-location / --identifier dk.stephenson.openrooms.installer --version "$RELEASE_VERSION" \
  ${package_signing[@]+"${package_signing[@]}"} "$work/$package"
if [[ $1 == mac-release ]]; then
  pkgutil --check-signature "$work/$package"
  xcrun notarytool submit "$work/$package" --keychain "$NOTARY_KEYCHAIN" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$work/$package"
  xcrun stapler validate "$work/$package"
  spctl --assess --type install "$work/$package"
fi
mv "$work/$package" "$out/$package"
if [[ -n $seed ]]; then
  sign=build/sparkle/bin/sign_update
  signature=$("$sign" -f - -p "$out/$package" <<< "$seed")
  "$sign" -f - --verify "$out/$package" "$signature" <<< "$seed"
  cat > "$out/appcast.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>OpenRooms</title>
    <sparkle:bundleIdentifier>dk.stephenson.openrooms</sparkle:bundleIdentifier>
    <item>
      <title>OpenRooms $RELEASE_VERSION</title>
      <description>Quit your meeting apps before installing. Restart your Mac after installation to load the updated audio driver.</description>
      <sparkle:version>$version</sparkle:version>
      <sparkle:shortVersionString>$RELEASE_VERSION</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>15.0</sparkle:minimumSystemVersion>
      <enclosure url="https://github.com/stephenson/openrooms/releases/download/v$RELEASE_VERSION/OpenRooms-macOS-v$RELEASE_VERSION.pkg"
        length="$(stat -f %z "$out/$package")" type="application/octet-stream" sparkle:installationType="package" sparkle:edSignature="$signature"/>
    </item>
  </channel>
</rss>
XML
  "$sign" -f - "$out/appcast.xml" <<< "$seed"
  "$sign" -f - --verify "$out/appcast.xml" <<< "$seed"
fi
printf '%s\n' "$RELEASE_VERSION" > "$out/VERSION"
cp INSTALL.md "$out/"
