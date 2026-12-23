import asyncio
import hashlib
import io
import json
import logging
import re
import shutil
import subprocess
import tarfile
import time

import aiohttp


API = 'https://api.github.com/repos/stephenson/openrooms/releases'
MAX_SIZE = 8 * 1024 * 1024
FILES = {'admin.py', 'admin.html', 'install.html', 'display.py', 'media.py', 'receiver.py',
         'speakerphone.py', 'wayland.py', 'updates.py', 'VERSION'}


def version(text):
    if not re.fullmatch(r'(0|[1-9][0-9]*)(\.(0|[1-9][0-9]*)){2}', text):
        raise ValueError('Invalid release version')
    return tuple(map(int, text.split('.')))


async def fetch(session, path, token=None):
    headers = {'Accept': 'application/octet-stream' if path.startswith('assets/') else 'application/vnd.github+json'}
    if token:
        headers['Authorization'] = f'Bearer {token}'
    async with session.get(f'{API}/{path}', headers=headers, allow_redirects=False) as response:
        if response.status == 302 and path.startswith('assets/'):
            location = response.headers['Location']
            if not location.startswith('https://'):
                raise ValueError('Expected HTTPS asset')
            async with session.get(location, allow_redirects=False) as asset:
                return await read(asset)
        return await read(response)


async def read(response):
    response.raise_for_status()
    if response.status != 200:
        raise ValueError('Unexpected release response')
    data = bytearray()
    async for chunk in response.content.iter_chunked(65536):
        data.extend(chunk)
        if len(data) > MAX_SIZE:
            raise ValueError('Release too large')
    return data


async def download(root):
    token = None
    async with aiohttp.ClientSession(timeout=aiohttp.ClientTimeout(total=30)) as session:
        try:
            metadata = await fetch(session, 'latest')
        except aiohttp.ClientResponseError as error:
            if error.status != 404 or not shutil.which('gh'):
                raise
            output = await asyncio.to_thread(subprocess.check_output, ['gh', 'auth', 'token', '--hostname', 'github.com'],
                                             timeout=10, stderr=subprocess.DEVNULL)
            token = output.decode().strip()
            metadata = await fetch(session, 'latest', token)
        release = json.loads(metadata)
        tag = release['tag_name']
        if release['draft'] or release['prerelease'] or not tag.startswith('v'):
            return
        target = tag[1:]
        current = (root / 'current/VERSION').read_text().strip()
        if version(target) <= version(current):
            return
        if (root / 'failed').exists() and (root / 'failed').read_text() == target:
            return
        asset, = (a for a in release['assets'] if a['name'] == f'OpenRooms-Pi-{tag}.tar.gz')
        data = await fetch(session, f"assets/{int(asset['id'])}", token)
        if asset['digest'] != 'sha256:' + hashlib.sha256(data).hexdigest():
            raise ValueError('Wrong asset digest')
        return target, data


def stage(root, target, data):
    slot = root / ('b' if (root / 'current').readlink().name == 'a' else 'a')
    if slot.exists():
        shutil.rmtree(slot)
    slot.mkdir()
    remaining = FILES.copy()
    with tarfile.open(fileobj=io.BytesIO(data), mode='r|gz') as archive:
        for entry in archive:
            if entry.offset_data + entry.size > MAX_SIZE or not entry.isfile():
                raise ValueError('Invalid receiver archive')
            name = entry.name.removeprefix('pi/')
            if entry.name != 'pi/' + name or name not in remaining:
                continue
            content = archive.extractfile(entry).read()
            if name.endswith('.py'):
                compile(content, name, 'exec')
            (slot / name).write_bytes(content)
            remaining.remove(name)
    if remaining or (slot / 'VERSION').read_text().strip() != target:
        raise ValueError('Incomplete or mismatched receiver archive')
    return slot


async def wait_idle(room):
    while room.busy or room.restart.is_set() or time.monotonic() - room.idle_since < 60:
        await asyncio.sleep(10)


async def check(room, root):
    await wait_idle(room)
    update = await download(root)
    if not update:
        return
    await wait_idle(room)
    slot = await asyncio.to_thread(stage, root, *update)
    await wait_idle(room)
    (root / 'pending').symlink_to(slot.name)
    room.maintenance = True
    room.restart.set()
    logging.info('Restarting idle receiver for Rooms %s', update[0])


async def monitor(room, root):
    await asyncio.sleep(15)
    while True:
        try:
            rollback = root / 'rollback'
            if rollback.is_symlink():
                rollback.unlink()
                logging.info('Rooms update started successfully')
            await check(room, root)
        except (aiohttp.ClientError, OSError, ValueError, KeyError, TypeError, SyntaxError, tarfile.TarError,
                subprocess.SubprocessError, EOFError) as error:
            logging.warning('Rooms update failed (%s). Retrying in one hour.', type(error).__name__)
        await asyncio.sleep(3600)
