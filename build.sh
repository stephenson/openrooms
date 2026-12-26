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

if [[ $1 == mac-release ]]; then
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
  "${signing[@]}" build
Audio/scripts/build.sh
root="$work/root"
app="$root/Applications/OpenRooms.app"
camera="$app/Contents/Library/SystemExtensions/dk.stephenson.openrooms.camera.systemextension"
driver="$root/Library/Audio/Plug-Ins/HAL/RoomAudio.driver"
ditto 'build/Build/Products/Release/OpenRooms.app' "$app"
ditto Audio/build/RoomAudio.driver "$driver"
python3 bundle-media.py "$app"
if [[ $1 == mac ]]; then
  codesign --force --sign - "$app/Contents/Frameworks/Sentry.framework"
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
printf '%s\n' "$RELEASE_VERSION" > "$out/VERSION"
cp INSTALL.md "$out/"
