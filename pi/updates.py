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


async def download(updater, install):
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
        updater.latest = None
        updater.available = False
        updater.checked = int(time.time())
        release = json.loads(metadata)
        tag = release['tag_name']
        if release['draft'] or release['prerelease'] or not isinstance(tag, str) or not tag.startswith('v'):
            updater.error = 'No stable version is available from GitHub.'
            return
        target = tag[1:]
        try:
            newer = version(target) > version(updater.current)
        except ValueError:
            updater.error = 'The latest release has an invalid version number.'
            return
        assets = [a for a in release.get('assets', []) if isinstance(a, dict)
                  and a.get('name') == f'OpenRooms-Pi-{tag}.tar.gz']
        if (len(assets) != 1 or type(assets[0].get('id')) is not int or assets[0]['id'] <= 0
                or not re.fullmatch(r'sha256:[0-9a-f]{64}', str(assets[0].get('digest')))
                or assets[0].get('state', 'uploaded') != 'uploaded'):
            updater.error = 'The latest release has no verified Raspberry Pi download.'
            return
        asset = assets[0]
        updater.latest = target
        updater.available = newer and target != updater.failed
        if not updater.available or not install:
            return
        data = await fetch(session, f"assets/{asset['id']}", token)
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


def in_window(start, end, now):
    return start <= now < end if start < end else now >= start or now < end


class Updater:
    def __init__(self, room, root):
        self.room = room
        self.root = root
        self.current = (root / 'current/VERSION').read_text().strip()
        self.failed = (root / 'failed').read_text().strip() if (root / 'failed').exists() else None
        self.schedule = dict(enabled=True, start='02:00', end='05:00')
        self.path = root / 'schedule.json'
        if self.path.exists():
            try:
                self.schedule = self.validate(json.loads(self.path.read_text()))
            except (OSError, ValueError):
                self.schedule['enabled'] = False
                logging.warning('Invalid update schedule. Automatic installation disabled.')
        self.latest = self.checked = self.error = None
        self.available = self.running = False
        self.next_check = self.retry = 0

    def validate(self, values):
        if (not isinstance(values, dict) or values.keys() != self.schedule.keys()
                or not isinstance(values['enabled'], bool) or values['start'] == values['end']
                or not all(isinstance(values[k], str) and re.fullmatch(r'(?:[01][0-9]|2[0-3]):[0-5][0-9]', values[k])
                           for k in ('start', 'end'))):
            raise ValueError('Choose different start and end times.')
        return values

    def configure(self, values):
        self.validate(values)
        temp = self.path.with_suffix('.tmp')
        temp.write_text(json.dumps(values))
        temp.replace(self.path)
        self.schedule = values

    @property
    def verifying(self):
        return (self.root / 'rollback').is_symlink()

    def status(self):
        return dict(current=self.current, latest=self.latest, checked=self.checked, available=self.available,
                    failed=self.failed, schedule=self.schedule, running=self.running, error=self.error,
                    timezone=time.strftime('%Z'), verifying=self.verifying)

    def scheduled(self):
        return self.schedule['enabled'] and in_window(self.schedule['start'], self.schedule['end'], time.strftime('%H:%M'))

    def idle(self, manual):
        return not self.verifying and not self.room.busy and not self.room.restart.is_set() and (
            manual or (self.scheduled() and time.monotonic() - self.room.idle_since >= 60))

    async def check(self, install=False, manual=False):
        if self.running or self.room.busy or (install and not self.idle(manual)):
            return False
        self.running = True
        self.error = None
        since = self.room.idle_since
        try:
            update = await download(self, install)
            if not update:
                return False
            if not self.idle(manual) or self.room.idle_since != since:
                return False
            slot = await asyncio.to_thread(stage, self.root, *update)
            if not self.idle(manual) or self.room.idle_since != since:
                return False
            (self.root / 'pending').symlink_to(slot.name)
            self.room.maintenance = True
            self.room.changed.set()
            asyncio.get_running_loop().call_later(2, self.room.restart.set)
            self.room.display.updating(self.room.name)
            logging.info('Restarting idle receiver for OpenRooms %s', update[0])
            return True
        except (aiohttp.ClientError, OSError, ValueError, KeyError, TypeError, SyntaxError, tarfile.TarError,
                subprocess.SubprocessError, EOFError) as error:
            self.error = 'Could not update. Check Wi-Fi and GitHub access, then try again.'
            self.retry = time.monotonic() + 3600
            logging.error('OpenRooms update failed (%s). Retrying in one hour.', type(error).__name__,
                          extra={'failure': 'update'})
            return False
        finally:
            self.running = False
            self.next_check = time.monotonic() + 3600

    async def monitor(self):
        await asyncio.sleep(15)
        rollback = self.root / 'rollback'
        if rollback.is_symlink():
            rollback.unlink()
            logging.info('OpenRooms update started successfully')
        while True:
            now = time.monotonic()
            if not self.room.busy and now - self.room.idle_since >= 60 and now >= self.retry:
                install = self.scheduled()
                if now >= self.next_check or (install and self.available):
                    await self.check(install=install)
            await asyncio.sleep(10)
