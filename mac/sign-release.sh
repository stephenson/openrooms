#!/bin/bash
set -euo pipefail

[[ ${GITHUB_ACTIONS:-} == true && ${GITHUB_REF:-} == refs/heads/main && ${GITHUB_EVENT_NAME:-} == workflow_dispatch ]] || exit 1
source Release/version.sh
: "${CERTIFICATE_P12:?}" "${CERTIFICATE_PASSWORD:?}" "${APP_PROFILE:?}" "${CAMERA_PROFILE:?}"
: "${APPLE_ID:?}" "${APPLE_TEAM_ID:?}" "${APPLE_APP_PASSWORD:?}"
[[ $APPLE_TEAM_ID == WVGZDYAYU6 ]] || exit 1

work=$(mktemp -d)
keychain="$work/release.keychain-db"
profiles="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
cleanup() {
  security delete-keychain "$keychain" || true
  if [[ -n ${APP_PROFILE_UUID:-} ]]; then rm -f "$profiles/$APP_PROFILE_UUID.provisionprofile"; fi
  if [[ -n ${CAMERA_PROFILE_UUID:-} ]]; then rm -f "$profiles/$CAMERA_PROFILE_UUID.provisionprofile"; fi
  rm -rf "$work"
}
trap cleanup EXIT
password=$(openssl rand -hex 32)
security create-keychain -p "$password" "$keychain"
security set-keychain-settings -lut 3600 "$keychain"
security unlock-keychain -p "$password" "$keychain"
security list-keychains -d user -s "$keychain" "$HOME/Library/Keychains/login.keychain-db"
printf '%s' "$CERTIFICATE_P12" | base64 -D > "$work/identities.p12"
security import "$work/identities.p12" -k "$keychain" -P "$CERTIFICATE_PASSWORD" -T /usr/bin/codesign -T /usr/bin/pkgbuild
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$keychain" >/dev/null

mkdir -p "$profiles"
install_profile() {
  local uuid
  printf '%s' "$1" | base64 -D > "$work/profile.provisionprofile"
  security cms -D -i "$work/profile.provisionprofile" -o "$work/$2.plist"
  uuid=$(plutil -extract UUID raw "$work/$2.plist")
  cp "$work/profile.provisionprofile" "$profiles/$uuid.provisionprofile"
  printf '%s' "$uuid"
}
APP_PROFILE_UUID=$(install_profile "$APP_PROFILE" app)
CAMERA_PROFILE_UUID=$(install_profile "$CAMERA_PROFILE" camera)
OPENROOMS_TEAM_ID=$(plutil -extract TeamIdentifier.0 raw "$work/app.plist")
[[ $OPENROOMS_TEAM_ID == "$APPLE_TEAM_ID" ]] || exit 1
[[ $OPENROOMS_TEAM_ID == "$(plutil -extract TeamIdentifier.0 raw "$work/camera.plist")" ]] || exit 1
[[ $(/usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.application-identifier' "$work/app.plist") == "$APPLE_TEAM_ID.dk.stephenson.openrooms" ]] || exit 1
[[ $(/usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.application-identifier' "$work/camera.plist") == "$APPLE_TEAM_ID.dk.stephenson.openrooms.camera" ]] || exit 1
security find-identity -v "$keychain" > "$work/identities"
SIGN_IDENTITY=$(awk -F '"' '/"Developer ID Application: Mindful Software ApS / {print $2; exit}' "$work/identities")
INSTALLER_IDENTITY=$(awk -F '"' '/"Developer ID Installer: Mindful Software ApS / {print $2; exit}' "$work/identities")
export APP_PROFILE_UUID CAMERA_PROFILE_UUID OPENROOMS_TEAM_ID SIGN_IDENTITY INSTALLER_IDENTITY

[[ $SIGN_IDENTITY == *"($APPLE_TEAM_ID)" && $INSTALLER_IDENTITY == *"($APPLE_TEAM_ID)" ]] || exit 1
export NOTARY_PROFILE=openrooms NOTARY_KEYCHAIN="$keychain"
xcrun notarytool store-credentials "$NOTARY_PROFILE" --keychain "$keychain" \
  --apple-id "$APPLE_ID" --team-id "$APPLE_TEAM_ID" --password "$APPLE_APP_PASSWORD"
unset CERTIFICATE_P12 CERTIFICATE_PASSWORD APP_PROFILE CAMERA_PROFILE APPLE_ID APPLE_APP_PASSWORD
./build.sh mac-release
