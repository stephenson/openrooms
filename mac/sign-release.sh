#!/bin/bash
set -euo pipefail

[[ ${GITHUB_ACTIONS:-} == true && ${GITHUB_REF:-} == refs/heads/main && ${GITHUB_EVENT_NAME:-} == workflow_dispatch ]]
: "${DEVELOPER_ID_P12:?}" "${P12_PASSWORD:?}" "${APP_PROFILE:?}" "${CAMERA_PROFILE:?}"
: "${NOTARY_KEY:?}" "${NOTARY_KEY_ID:?}" "${NOTARY_ISSUER_ID:?}"

work=$(mktemp -d)
keychain="$work/release.keychain-db"
trap 'security delete-keychain "$keychain" || true; rm -rf "$work"' EXIT
password=$(openssl rand -hex 32)
security create-keychain -p "$password" "$keychain"
security set-keychain-settings -lut 3600 "$keychain"
security unlock-keychain -p "$password" "$keychain"
security list-keychains -d user -s "$keychain" "$HOME/Library/Keychains/login.keychain-db"
printf '%s' "$DEVELOPER_ID_P12" | base64 -D > "$work/identities.p12"
security import "$work/identities.p12" -k "$keychain" -P "$P12_PASSWORD" -T /usr/bin/codesign -T /usr/bin/pkgbuild
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$keychain" >/dev/null

profiles="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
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
PHONE_ROOMS_TEAM_ID=$(plutil -extract TeamIdentifier.0 raw "$work/app.plist")
[[ $PHONE_ROOMS_TEAM_ID == "$(plutil -extract TeamIdentifier.0 raw "$work/camera.plist")" ]]
security find-identity -v "$keychain" > "$work/identities"
SIGN_IDENTITY=$(awk -F '"' '/"Developer ID Application: / {print $2; exit}' "$work/identities")
INSTALLER_IDENTITY=$(awk -F '"' '/"Developer ID Installer: / {print $2; exit}' "$work/identities")
export APP_PROFILE_UUID CAMERA_PROFILE_UUID PHONE_ROOMS_TEAM_ID SIGN_IDENTITY INSTALLER_IDENTITY

printf '%s' "$NOTARY_KEY" | base64 -D > "$work/AuthKey.p8"
export NOTARY_PROFILE=phone-rooms
xcrun notarytool store-credentials "$NOTARY_PROFILE" --key "$work/AuthKey.p8" \
  --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID"
unset DEVELOPER_ID_P12 P12_PASSWORD APP_PROFILE CAMERA_PROFILE NOTARY_KEY NOTARY_KEY_ID NOTARY_ISSUER_ID
./build.sh mac-release
