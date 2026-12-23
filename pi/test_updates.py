import asyncio
import hashlib
import io
import json
import tarfile
import time
from pathlib import Path
from unittest.mock import AsyncMock, Mock

import pytest

import updates
from activate import activate
from receiver import Room


@pytest.fixture
def installed(tmp_path):
    (tmp_path / 'a').mkdir()
    (tmp_path / 'a/VERSION').write_text('1.9.0')
    (tmp_path / 'current').symlink_to('a')
    return tmp_path


def package(version):
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode='w:gz') as archive:
        for name in updates.FILES:
            data = version.encode() if name == 'VERSION' else Path(__file__).with_name(name).read_bytes()
            entry = tarfile.TarInfo('pi/' + name)
            entry.size = len(data)
            archive.addfile(entry, io.BytesIO(data))
    return buffer.getvalue()


def release(data, tag='v1.10.0', prerelease=False):
    asset = dict(id=42, name=f'OpenRooms-Pi-{tag}.tar.gz', digest='sha256:' + hashlib.sha256(data).hexdigest())
    return json.dumps(dict(tag_name=tag, draft=False, prerelease=prerelease, assets=[asset]))


@pytest.mark.asyncio
async def test_protect_previous_version_during_startup(installed, monkeypatch):
    room = Room('Boardroom', Mock(), Mock())
    (installed / 'b').mkdir()
    (installed / 'b/VERSION').write_text('1.8.0')
    (installed / 'rollback').symlink_to('b')
    data = package('1.10.0')
    monkeypatch.setattr(updates, 'fetch', AsyncMock(side_effect=[release(data), data]))
    assert not await updates.Updater(room, installed).check(install=True, manual=True)
    activate(installed)
    assert (installed / 'current/VERSION').read_text() == '1.8.0'


@pytest.mark.asyncio
@pytest.mark.parametrize('invalid', [dict(assets=[]), dict(tag_name='stable'), dict(tag_name='vbad'),
                                     dict(prerelease=True), dict(draft=True), dict(assets=[dict(
                                         name='OpenRooms-Pi-v1.10.0.tar.gz', id=42, digest=None)])])
async def test_withdraw_unusable_update(installed, monkeypatch, invalid):
    room = Room('Boardroom', Mock(), Mock())
    room.idle_since -= 61
    updater = updates.Updater(room, installed)
    valid = release(b'')
    fetch = AsyncMock(side_effect=[valid, json.dumps(json.loads(valid) | invalid)])
    monkeypatch.setattr(updates, 'fetch', fetch)
    await updater.check()
    assert updater.available
    await updater.check()
    assert not updater.available and updater.latest is None and updater.error
    monkeypatch.setattr(updater, 'scheduled', lambda: True)
    monkeypatch.setattr(updates, 'asyncio', Mock(sleep=AsyncMock(side_effect=[None, None, asyncio.CancelledError()])))
    with pytest.raises(asyncio.CancelledError):
        await updater.monitor()
    assert fetch.await_count == 2


@pytest.mark.asyncio
async def test_meeting_during_update_and_failed_startup(installed, monkeypatch):
    room = Room('Boardroom', Mock(), Mock())
    room.idle_since -= 61
    room.maintenance = True
    data = package('1.10.0')
    calls = []

    async def fetch(session, path, token=None):
        calls.append(path)
        if path == 'latest':
            return release(data)
        room.peer = Mock(bluetooth=False, hevc_failed=False, close=AsyncMock())
        return data

    updater = updates.Updater(room, installed)
    monkeypatch.setattr(updater, 'scheduled', lambda: True)
    monkeypatch.setattr(updates, 'fetch', fetch)
    assert not await updater.check(install=True)
    assert not calls
    room.maintenance = False
    assert not await updater.check(install=True)
    assert calls == ['latest', 'assets/42']
    assert not (installed / 'b').exists() and not room.restart.is_set()
    await room.release(room.peer)
    assert not await updater.check(install=True)
    room.idle_since = time.monotonic() - 61
    monkeypatch.setattr(updates, 'fetch', AsyncMock(side_effect=[release(data), data]))
    assert await updater.check(install=True)
    assert room.busy
    room.display.updating.assert_called_once_with('Boardroom')
    await asyncio.wait_for(room.restart.wait(), 3)
    assert (installed / 'current/VERSION').read_text() == '1.9.0'
    activate(installed)
    assert (installed / 'current/VERSION').read_text() == '1.10.0'
    activate(installed)
    assert (installed / 'current/VERSION').read_text() == '1.9.0'
    monkeypatch.setattr(updates, 'fetch', fetch)
    assert await updates.download(updates.Updater(room, installed), True) is None
    assert calls[-1] == 'latest'


@pytest.mark.asyncio
async def test_meeting_starts_while_staging(installed, monkeypatch):
    room = Room('Boardroom', Mock(), Mock())
    room.idle_since -= 61
    data = package('1.10.0')
    monkeypatch.setattr(updates, 'fetch', AsyncMock(side_effect=[release(data), data]))

    async def stage_and_connect(stage, *args):
        slot = await asyncio.to_thread(stage, *args)
        room.peer = Mock()
        return slot

    monkeypatch.setattr(updates, 'asyncio', Mock(to_thread=stage_and_connect))
    assert not await updates.Updater(room, installed).check(install=True, manual=True)
    assert (installed / 'b/VERSION').read_text() == '1.10.0'
    assert not (installed / 'pending').is_symlink() and not room.restart.is_set()


@pytest.mark.asyncio
async def test_successful_update_survives_restart(installed, monkeypatch):
    room = Room('Boardroom', Mock(), Mock())
    room.idle_since -= 61
    data = package('1.10.0')
    monkeypatch.setattr(updates, 'fetch', AsyncMock(side_effect=[release(data), data]))
    assert await updates.Updater(room, installed).check(install=True, manual=True)
    activate(installed)
    monkeypatch.setattr(updates, 'asyncio', Mock(sleep=AsyncMock(side_effect=[None, asyncio.CancelledError()])))
    with pytest.raises(asyncio.CancelledError):
        await updates.Updater(room, installed).monitor()
    activate(installed)
    assert (installed / 'current/VERSION').read_text() == '1.10.0'


@pytest.mark.asyncio
@pytest.mark.parametrize('tag,preview', [('v1.9.0', False), ('v1.8.9', False), ('v1.10.0', True)])
async def test_skip_non_upgrades(installed, monkeypatch, tag, preview):
    fetch = AsyncMock(return_value=release(b'', tag, preview))
    monkeypatch.setattr(updates, 'fetch', fetch)
    assert await updates.download(updates.Updater(Mock(), installed), True) is None
    assert fetch.await_count == 1


@pytest.mark.asyncio
@pytest.mark.parametrize('corrupt', [True, False])
async def test_reject_corrupt_or_mismatched_update(installed, monkeypatch, corrupt):
    room = Room('Boardroom', Mock(), Mock())
    room.idle_since -= 61
    data = package('1.8.0')
    monkeypatch.setattr(updates, 'fetch', AsyncMock(side_effect=[release(data), b'corrupt' if corrupt else data]))
    updater = updates.Updater(room, installed)
    assert not await updater.check(install=True, manual=True)
    assert updater.error and updater.retry > time.monotonic()
    assert not room.busy and not room.restart.is_set()
    assert not (installed / 'pending').is_symlink()
    assert (installed / 'current/VERSION').read_text() == '1.9.0'


@pytest.mark.parametrize('now,expected', [('01:59', False), ('02:00', True), ('04:59', True), ('05:00', False)])
def test_schedule(installed, monkeypatch, now, expected):
    updater = updates.Updater(Mock(), installed)
    monkeypatch.setattr(time, 'strftime', lambda fmt: now)
    assert updater.scheduled() is expected
    updater.configure(dict(enabled=True, start='23:00', end='02:00'))
    assert updates.Updater(Mock(), installed).scheduled() is (now < '02:00')
    assert updates.in_window('23:00', '02:00', '23:59')


@pytest.mark.asyncio
async def test_disable_during_download(installed, monkeypatch):
    room = Room('Boardroom', Mock(), Mock())
    room.idle_since -= 61
    updater = updates.Updater(room, installed)
    monkeypatch.setattr(time, 'strftime', lambda fmt: '02:30')
    data = package('1.10.0')

    async def fetch(session, path, token=None):
        if path == 'latest':
            return release(data)
        updater.configure(dict(updater.schedule, enabled=False))
        return data

    monkeypatch.setattr(updates, 'fetch', fetch)
    assert not await updater.check(install=True)
    assert not (installed / 'pending').is_symlink()
    assert not updates.Updater(room, installed).scheduled()
    assert await updater.check(install=True, manual=True)
