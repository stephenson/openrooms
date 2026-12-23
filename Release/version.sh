if [[ ! ${RELEASE_VERSION:-} =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]; then
  echo 'Use a version like 1.2.3 without leading zeros.' >&2
  exit 1
fi
