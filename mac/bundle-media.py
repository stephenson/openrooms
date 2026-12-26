import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

contents = Path(sys.argv[1]) / 'Contents'
lib = Path('/Library/Frameworks/GStreamer.framework/Versions/Current/lib')
plugins = 'app applemedia audioconvert audioresample coreelements dtls nice opus playback rtp rtpmanager sctp srtp typefindfunctions videoconvertscale videoparsersbad webrtc'
pending = [(lib / 'gstreamer-1.0' / f'libgst{name}.dylib', contents / 'PlugIns') for name in plugins.split()]
identity = os.environ['SIGN_IDENTITY']
options = [] if identity == '-' else ['--options', 'runtime', '--timestamp']


def dependencies(binary):
    output = subprocess.check_output(['otool', '-L', binary], text=True)
    for path in re.findall(r'^\s+(.+?) \(compatibility version', output, re.M):
        if path.startswith(('/System/Library/', '/usr/lib/')):
            continue
        if path == '@rpath/Sparkle.framework/Versions/B/Sparkle':
            continue
        if not path.startswith('@rpath/') or Path(path).parent != Path('@rpath'):
            sys.exit(f'Unexpected dependency in {binary}: {path}')
        if Path(path).name != binary.name:
            pending.append((lib / Path(path).name, contents / 'Frameworks'))


dependencies(contents / 'MacOS/OpenRooms')
copied = set()
while pending:
    source, folder = pending.pop()
    if source in copied:
        continue
    copied.add(source)
    folder.mkdir(exist_ok=True)
    target = folder / source.name
    shutil.copyfile(source, target)
    target.chmod(0o755)
    dependencies(target)
    if set(subprocess.check_output(['lipo', '-archs', target], text=True).split()) != {'arm64', 'x86_64'}:
        sys.exit(f'Expected a universal library: {source}')
    subprocess.run(['codesign', '--force', '--sign', identity, *options, target], check=True)
