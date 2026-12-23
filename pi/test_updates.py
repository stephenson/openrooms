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

    waiting = asyncio.Queue()
    resume = asyncio.Queue()

    async def sleep(delay):
        waiting.put_nowait(delay)
        await resume.get()

    monkeypatch.setattr(updates, 'fetch', fetch)
    monkeypatch.setattr(updates, 'asyncio', Mock(sleep=sleep, to_thread=asyncio.to_thread))
    task = asyncio.create_task(updates.check(room, installed))
    async with asyncio.timeout(5):
        await waiting.get()
        assert not calls
        room.maintenance = False
        resume.put_nowait(None)
        await waiting.get()
        assert calls == ['latest', 'assets/42']
        assert not (installed / 'b').exists() and not room.restart.is_set()
        await room.release(room.peer)
        resume.put_nowait(None)
        await waiting.get()
        assert not room.restart.is_set()
        room.idle_since = time.monotonic() - 61
        resume.put_nowait(None)
        await task
    assert room.busy and room.restart.is_set()
    assert (installed / 'current/VERSION').read_text() == '1.9.0'
    activate(installed)
    assert (installed / 'current/VERSION').read_text() == '1.10.0'
    activate(installed)
    assert (installed / 'current/VERSION').read_text() == '1.9.0'
    assert await updates.download(installed) is None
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

    waiting = AsyncMock(side_effect=asyncio.CancelledError())
    monkeypatch.setattr(updates, 'asyncio', Mock(to_thread=stage_and_connect, sleep=waiting))
    with pytest.raises(asyncio.CancelledError):
        await updates.check(room, installed)
    waiting.assert_awaited_once()
    assert (installed / 'b/VERSION').read_text() == '1.10.0'
    assert not (installed / 'pending').is_symlink() and not room.restart.is_set()


@pytest.mark.asyncio
async def test_successful_update_survives_restart(installed, monkeypatch):
    room = Room('Boardroom', Mock(), Mock())
    room.idle_since -= 61
    data = package('1.10.0')
    monkeypatch.setattr(updates, 'fetch', AsyncMock(side_effect=[release(data), data]))
    await updates.check(room, installed)
    activate(installed)
    monkeypatch.setattr(updates, 'asyncio', Mock(sleep=AsyncMock(side_effect=[None, asyncio.CancelledError()])))
    with pytest.raises(asyncio.CancelledError):
        await updates.monitor(room, installed)
    activate(installed)
    assert (installed / 'current/VERSION').read_text() == '1.10.0'


@pytest.mark.asyncio
@pytest.mark.parametrize('tag,preview', [('v1.9.0', False), ('v1.8.9', False), ('v1.10.0', True)])
async def test_skip_non_upgrades(installed, monkeypatch, tag, preview):
    fetch = AsyncMock(return_value=release(b'', tag, preview))
    monkeypatch.setattr(updates, 'fetch', fetch)
    assert await updates.download(installed) is None
    assert fetch.await_count == 1


@pytest.mark.asyncio
@pytest.mark.parametrize('corrupt', [True, False])
async def test_reject_corrupt_or_mismatched_update(installed, monkeypatch, corrupt):
    room = Room('Boardroom', Mock(), Mock())
    room.idle_since -= 61
    data = package('1.8.0')
    monkeypatch.setattr(updates, 'fetch', AsyncMock(side_effect=[release(data), b'corrupt' if corrupt else data]))
    with pytest.raises(ValueError, match='digest' if corrupt else 'mismatched'):
        await updates.check(room, installed)
    assert not room.busy and not room.restart.is_set()
    assert not (installed / 'pending').is_symlink()
    assert (installed / 'current/VERSION').read_text() == '1.9.0'
