#!/bin/bash
set -euo pipefail

[[ $GITHUB_EVENT_NAME == workflow_dispatch && $GITHUB_REF == refs/heads/main ]]
source Release/version.sh
tag="v$RELEASE_VERSION"
tags=$(gh api --paginate "repos/$GITHUB_REPOSITORY/tags?per_page=100" --jq '.[].name')
latest=$(printf '%s\n' "$tags" | sed -nE '/^v[0-9]+\.[0-9]+\.[0-9]+$/p' | sort -V | tail -1)
if [[ -n $latest ]] && ! printf '%s\n' "$latest" "$tag" | sort -V -C -u; then
  echo "Choose a version newer than $latest." >&2
  exit 1
fi

cd dist
mac="OpenRooms-macOS-$tag.zip"
pi="OpenRooms-Pi-$tag.tar.gz"
cp PhoneRooms-Pi/pi/PhoneRooms-Pi.tar.gz "$pi"
cp PhoneRooms-Pi/install install
test -s install
bash -n install
[[ $(tar -xOf "$pi" pi/VERSION) == "$RELEASE_VERSION" ]]
[[ $(cat PhoneRooms-Mac/VERSION) == "$RELEASE_VERSION" ]]
(
  cd PhoneRooms-Mac
  files=(PhoneRooms.pkg gstreamer-*-universal.pkg INSTALL.md VERSION)
  for file in "${files[@]}"; do test -s "$file"; done
  python3 -m zipfile -c "../$mac" "${files[@]}"
)
sha256sum "$mac" "$pi" install > SHA256SUMS
gh release create "$tag" --repo "$GITHUB_REPOSITORY" --target "$GITHUB_SHA" \
  --title "OpenRooms $tag" --generate-notes "$mac" "$pi" install SHA256SUMS
