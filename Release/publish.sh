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
drafts=".[] | select(.draft and (.tag_name == \"$tag\" or .name == \"OpenRooms $tag\")) | .id"
id=$(gh api --paginate "repos/$GITHUB_REPOSITORY/releases?per_page=100" --jq "$drafts")
if [[ -n $id ]]; then
  echo "Delete the incomplete draft for $tag before retrying." >&2
  exit 1
fi

cd dist
mac="OpenRooms-macOS-$tag.pkg"
pi="OpenRooms-Pi-$tag.tar.gz"
cp OpenRooms-Pi/pi/OpenRooms-Pi.tar.gz "$pi"
cp OpenRooms-Pi/install install
test -s install
bash -n install
[[ $(tar -xOf "$pi" pi/VERSION) == "$RELEASE_VERSION" ]]
[[ $(cat OpenRooms-Mac/VERSION) == "$RELEASE_VERSION" ]]
cp OpenRooms-Mac/OpenRooms.pkg "$mac"
test -s "$mac"
cp OpenRooms-Mac/appcast.xml appcast.xml
grep -Fq "url=\"https://github.com/$GITHUB_REPOSITORY/releases/download/$tag/$mac\"" appcast.xml
files=("$mac" "$pi" install appcast.xml)
sha256sum "${files[@]}" > SHA256SUMS
gh release create "$tag" --repo "$GITHUB_REPOSITORY" --target "$GITHUB_SHA" --draft \
  --title "OpenRooms $tag" --generate-notes "${files[@]}" SHA256SUMS
id=$(gh api --paginate "repos/$GITHUB_REPOSITORY/releases?per_page=100" --jq "$drafts")
[[ $id =~ ^[0-9]+$ ]]
sha256sum "${files[@]}" SHA256SUMS | awk '{print $2, "sha256:" $1}' | sort > expected
gh api "repos/$GITHUB_REPOSITORY/releases/$id/assets?per_page=100" --jq '.[] | "\(.name) \(.digest)"' | sort > uploaded
if ! cmp -s expected uploaded; then
  echo "Uploaded assets do not match the build. Delete draft $id and retry." >&2
  diff expected uploaded >&2 || true
  exit 1
fi
gh api -X PATCH "repos/$GITHUB_REPOSITORY/releases/$id" -F draft=false -f make_latest=true --jq .html_url
