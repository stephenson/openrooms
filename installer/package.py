import base64
import hashlib
import io
import sys
import tarfile
from pathlib import Path


archive = io.BytesIO()
with tarfile.open(fileobj=archive, mode='w:gz') as tar:
    for name in sys.argv[1:]:
        path = Path(name)
        if path.parent != Path('pi') or path.is_symlink() or not path.is_file():
            raise ValueError(name)
        tar.add(path, recursive=False)

data = archive.getvalue()
print('''#!/bin/bash
set -euo pipefail
install_rooms() (
    if [[ $EUID == 0 ]]; then
        echo 'Run as the desktop user, without sudo.' >&2
        exit 1
    fi
    if [[ $(uname -sm) != 'Linux aarch64' ]] || ! grep -qx 'VERSION_CODENAME=trixie' /etc/os-release; then
        echo 'Use Raspberry Pi OS Desktop 64-bit (Trixie).' >&2
        exit 1
    fi
    exec </dev/tty
    work=$(mktemp -d)
    trap 'rm -rf "$work"' EXIT
    cd "$work"
    base64 -d > rooms.tar.gz <<'ROOMS_ARCHIVE'
''' + base64.encodebytes(data).decode('ascii') + '''ROOMS_ARCHIVE
    echo "''' + hashlib.sha256(data).hexdigest() + '''  rooms.tar.gz" | sha256sum -c -
    tar -xzf rooms.tar.gz
    ./pi/install.sh
)
install_rooms''')
