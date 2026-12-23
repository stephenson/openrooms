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
    tar -czf dist/pi/PhoneRooms-Pi.tar.gz README.md -C dist "${files[@]}"
    tar -xOf dist/pi/PhoneRooms-Pi.tar.gz pi/install.sh | cmp - pi/install.sh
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
runtime=gstreamer-1.0-1.28.10-universal.pkg
if [[ -n ${RUNNER_TEMP:-} && -f $RUNNER_TEMP/$runtime ]]; then
  cp "$RUNNER_TEMP/$runtime" "$out/$runtime"
else
  curl -fsSL --retry 3 "https://gstreamer.freedesktop.org/data/pkg/osx/1.28.10/$runtime" -o "$out/$runtime"
fi
(cd "$out" && echo "aefcfc170d13fdefc88823bfd0705da5e6cf7d9e99fd4c6f97145777aa3a67b9  $runtime" | shasum -a 256 -c -)

if [[ $1 == mac-release ]]; then
  : "${PHONE_ROOMS_TEAM_ID:?}" "${APP_PROFILE_UUID:?}" "${CAMERA_PROFILE_UUID:?}"
  : "${SIGN_IDENTITY:?}" "${INSTALLER_IDENTITY:?}" "${NOTARY_PROFILE:?}"
  signing=(CODE_SIGN_STYLE=Manual "CODE_SIGN_IDENTITY=$SIGN_IDENTITY" "DEVELOPMENT_TEAM=$PHONE_ROOMS_TEAM_ID"
           "ROOM_APP_PROFILE=$APP_PROFILE_UUID" "ROOM_CAMERA_PROFILE=$CAMERA_PROFILE_UUID" OTHER_CODE_SIGN_FLAGS=--timestamp)
  package_signing=(--sign "$INSTALLER_IDENTITY" --timestamp)
  package=PhoneRooms.pkg
else
  signing=(CODE_SIGNING_ALLOWED=NO)
  package=PhoneRooms-Test.pkg
  export SIGN_IDENTITY=-
fi

xcodegen generate
xcodebuild -project PhoneRooms.xcodeproj -scheme PhoneRooms -configuration Release \
  -derivedDataPath build ARCHS='arm64 x86_64' ONLY_ACTIVE_ARCH=NO CURRENT_PROJECT_VERSION="$version" MARKETING_VERSION="$RELEASE_VERSION" \
  "${signing[@]}" build
Audio/scripts/build.sh
root="$work/root"
app="$root/Applications/Phone Rooms.app"
camera="$app/Contents/Library/SystemExtensions/inc.phone.rooms.camera.systemextension"
driver="$root/Library/Audio/Plug-Ins/HAL/RoomAudio.driver"
ditto 'build/Build/Products/Release/Phone Rooms.app' "$app"
ditto Audio/build/RoomAudio.driver "$driver"
if [[ $1 == mac ]]; then
  codesign --force --sign - "$camera"
  codesign --force --sign - "$app"
fi
for bundle in "$app" "$camera" "$driver"; do
  codesign --verify --strict "$bundle"
  [[ $(plutil -extract CFBundleShortVersionString raw "$bundle/Contents/Info.plist") == "$RELEASE_VERSION" ]]
  executable=$(plutil -extract CFBundleExecutable raw "$bundle/Contents/Info.plist")
  lipo "$bundle/Contents/MacOS/$executable" -verify_arch arm64 x86_64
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
  --install-location / --identifier inc.phone.rooms.installer --version "$RELEASE_VERSION" \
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
