import asyncio
import json
import os
import ssl
import subprocess
import sys
import time
from contextlib import asynccontextmanager
from fractions import Fraction
from pathlib import Path
from unittest.mock import AsyncMock, Mock

import av
import numpy as np
import pytest
import pytest_asyncio
import trustme
from aiohttp import TCPConnector
from aiohttp.test_utils import TestClient, TestServer
from aioice.ice import StunProtocol
from aiortc import MediaStreamTrack, RTCConfiguration, RTCPeerConnection, RTCRtpSender, RTCSessionDescription
from aiortc.sdp import SessionDescription

from admin import add_pages
from media import Devices, Gst, GstSdp, GstWebRTC, Peer, probe_hevc
from receiver import Room
from speakerphone import Speakerphone, refresh
from updates import Updater


def test_sentry_excludes_room_data():
    result = subprocess.run([sys.executable, '-c', '''
import json, logging, os, receiver, sentry_sdk
from sentry_sdk.transport import Transport

class Capture(Transport):
    def capture_envelope(self, envelope):
        print(json.dumps(envelope.get_event()))

receiver.start_reporting()
assert not sentry_sdk.is_initialized()
os.environ['SHARE_ERROR_REPORTS'] = 'yes'
receiver.start_reporting()
sentry_sdk.get_client().transport = Capture()
secret = 'private-room.local:8443/session?code=135791'
logging.error('Unrelated: %s', secret)
logging.error('Room media stopped: %s', secret, extra={'failure': 'media'})
try:
    raise RuntimeError(secret)
except RuntimeError:
    logging.exception('Unexpected failure: %s', secret)
'''], cwd=Path(__file__).parent, capture_output=True, text=True, check=True,
        env={**os.environ, 'OPENROOMS_SENTRY_DSN': 'https://public@example.invalid/1',
             'SHARE_ERROR_REPORTS': 'no', 'PYGAME_HIDE_SUPPORT_PROMPT': '1'})
    assert 'private-room' not in result.stdout and '135791' not in result.stdout
    media, failure = map(json.loads, result.stdout.splitlines())
    assert media['message'] == 'Room media failed'
    assert failure['release'].startswith('openrooms-pi@')
    exception = failure['exception']['values'][-1]
    assert exception['type'] == 'RuntimeError'
    assert 'lineno' in exception['stacktrace']['frames'][-1]


class Source(MediaStreamTrack):
    def __init__(self, kind):
        super().__init__()
        self.kind = kind
        self.frames = asyncio.Queue(maxsize=1)

    def put(self, frame):
        if self.frames.full():
            self.frames.get_nowait()
        self.frames.put_nowait(frame)

    async def recv(self):
        return await self.frames.get()


async def microphone_frames(mic, source):
    pts = 0
    while True:
        count, data = mic.read()
        if count:
            frame = av.AudioFrame(format='s16', layout='mono', samples=count)
            frame.planes[0].update(data)
            frame.sample_rate = 48000
            frame.pts, frame.time_base = pts, Fraction(1, 48000)
            pts += count
            source.put(frame)
        await asyncio.sleep(.002)


async def playback(track, speaker):
    converter = av.AudioResampler(format='s16', layout='mono', rate=48000)
    while True:
        for frame in converter.resample(await track.recv()):
            speaker.write(frame.to_ndarray().tobytes())


async def color_bars(source, channel):
    pixels = np.zeros((180, 320, 3), np.uint8)
    pixels[:, :160, channel] = 255
    pts = 0
    while True:
        frame = av.VideoFrame.from_ndarray(pixels, format='rgb24').reformat(format='yuv420p')
        frame.pts, frame.time_base = pts, Fraction(1, 90000)
        source.put(frame)
        pts += 3000
        await asyncio.sleep(1 / 30)


class Tone:
    def __init__(self, hz):
        self.samples = (8000 * np.sin(np.arange(960) * hz * np.pi / 24000)).astype('<i2')
        self.next = 0

    def read(self):
        if time.monotonic() < self.next:
            return 0, b''
        self.next = time.monotonic() + 0.02
        return 960, self.samples.tobytes()


class Speaker:
    def __init__(self):
        self.tones = asyncio.Queue()

    def write(self, data):
        samples = np.frombuffer(data, dtype='<i2')
        self.tones.put_nowait(np.argmax(abs(np.fft.rfft(samples))) * 48000 / len(samples))
        return len(samples)


class SyntheticRoom(Devices):
    def __init__(self):
        self.opened = False
        self.camera_size = '1280x720'

    def capture(self, kind):
        self.opened = True
        if kind == 'audio':
            return 'audiotestsrc is-live=true freq=900 samplesperbuffer=960', None
        return ('videotestsrc is-live=true pattern=green ! video/x-raw,width=640,height=720,framerate=30/1 ! '
                'videobox right=-640', None)

    def output(self):
        return 'appsink name=output sync=false max-buffers=8 drop=true', None


@pytest_asyncio.fixture
async def receiver(tmp_path):
    ca = trustme.CA()
    server_tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ca.issue_cert('127.0.0.1').configure_cert(server_tls)
    client_tls = ssl.create_default_context()
    ca.configure_trust(client_tls)
    room = Room('Copenhagen', Mock(), SyntheticRoom())
    room.speakerphone = Speakerphone(tmp_path)
    app = room.app()
    (tmp_path / 'admin.key').write_text('test' * 10)
    add_pages(app, room, tmp_path, dict(NAME=room.name, INTERFACE='wlan0', CAMERA='/dev/video0',
              AUDIO='default', SPEAKER='default', CAMERA_SIZE='1280x720', SHARE_4K='no', INSTALL_URL=''))
    server = TestServer(app, scheme='https')
    await server.start_server(ssl=server_tls)
    async with TestClient(server, connector=TCPConnector(ssl=client_tls)) as client:
        yield room, client
        await room.release(room.peer)


@pytest.mark.asyncio
async def test_pairing(receiver):
    room, client = receiver
    assert await (await client.get('/status')).json() == {
        'name': 'Copenhagen', 'busy': False, 'share4K': False, 'hevc': False}
    code = room.code
    room.deadline = 0
    await room.tick()
    assert room.code != code
    for status in [403] * 5 + [429]:
        result = await client.post('/session', json={'code': code, 'conference': True, 'sdp': ''})
        assert result.status == status
    assert not room.devices.opened
    assert (await client.delete('/session')).status == 403


@pytest.mark.asyncio
async def test_admin(receiver, tmp_path):
    room, client = receiver
    headers = {'Authorization': 'Bearer ' + 'test' * 10}
    assert (await client.get('/admin/settings')).status == 401
    assert (await client.post('/admin/restart', json={}, headers={'Authorization': 'Bearer ' + room.code})).status == 401
    data = await (await client.get('/admin/settings', headers=headers)).json()
    values = data['settings']
    assert values['SHARE_ERROR_REPORTS'] == 'no'
    for bad in [dict(SHARE_ERROR_REPORTS='true'), dict(NAME='Oslo\nNAME=Other'), dict(NAME='--help'), dict(CAMERA='/etc/passwd'),
                dict(INSTALL_URL='http://example.org'), dict(SHARE_4K='maybe')]:
        assert (await client.post('/admin/save', headers=headers, json=values | bad)).status == 400
    assert not room.restart.is_set()
    values.update(NAME='Oslo West', SHARE_4K='yes', INSTALL_URL='https://example.org/rooms')
    assert (await client.post('/admin/save', headers=headers, json=values)).status == 202
    assert room.restart.is_set()
    assert 'NAME="Oslo West"' in (tmp_path / 'room.env').read_text()
    assert 'SHARE_4K="yes"' in (tmp_path / 'room.env').read_text()
    assert 'SHARE_ERROR_REPORTS="no"' in (tmp_path / 'room.env').read_text()


@pytest.mark.asyncio
async def test_update_controls(receiver, tmp_path, monkeypatch):
    room, client = receiver
    (tmp_path / 'current').mkdir()
    (tmp_path / 'current/VERSION').write_text('1.2.0')
    room.updater = Updater(room, tmp_path)
    headers = {'Authorization': 'Bearer ' + 'test' * 10}
    for action in ('schedule', 'check', 'update'):
        assert (await client.post('/admin/' + action, json={})).status == 401
    settings = await (await client.get('/admin/settings', headers=headers)).json()
    schedule = settings['updates']['schedule']
    assert schedule == dict(enabled=True, start='02:00', end='05:00')
    for bad in [dict(start='05:00'), dict(end='24:00'), dict(enabled='false')]:
        assert (await client.post('/admin/schedule', headers=headers, json=schedule | bad)).status == 400
    schedule['enabled'] = False
    assert (await client.post('/admin/schedule', headers=headers, json=schedule)).status == 200
    assert not Updater(room, tmp_path).scheduled()
    room.maintenance = True
    assert (await client.post('/admin/update', headers=headers, json={})).status == 409
    room.maintenance = False

    async def metadata(session, path, token=None):
        assert path == 'latest'
        asset = dict(id=7, name='OpenRooms-Pi-v1.3.0.tar.gz', digest='sha256:' + 'a' * 64)
        return json.dumps(dict(tag_name='v1.3.0', draft=False, prerelease=False, assets=[asset]))

    monkeypatch.setattr('updates.fetch', metadata)
    info = await (await client.post('/admin/check', headers=headers, json={})).json()
    assert info['available'] and info['latest'] == '1.3.0' and info['checked']
    assert not room.restart.is_set()


@pytest.mark.asyncio
@pytest.mark.parametrize('action', ['restart', 'save', 'update'])
async def test_no_restart_until_update_confirmed(receiver, tmp_path, action):
    room, client = receiver
    (tmp_path / 'current').mkdir()
    (tmp_path / 'current/VERSION').write_text('1.2.0')
    (tmp_path / 'rollback').symlink_to('previous')
    room.updater = Updater(room, tmp_path)
    headers = {'Authorization': 'Bearer ' + 'test' * 10}
    info = await (await client.get('/admin/settings', headers=headers)).json()
    room.updater.check = AsyncMock(return_value=True)
    response = await client.post('/admin/' + action, headers=headers, json=info['settings'])
    assert response.status == 409
    assert not room.restart.is_set() and not (tmp_path / 'room.env').exists()
    room.updater.check.assert_not_awaited()
    (tmp_path / 'rollback').unlink()
    assert (await client.post('/admin/' + action, headers=headers, json=info['settings'])).status == 202


@pytest.mark.asyncio
async def test_speakerphone(receiver, tmp_path, monkeypatch):
    room, client = receiver
    headers = {'Authorization': 'Bearer ' + 'test' * 10}
    device = dict(address='AA:BB:CC:DD:EE:FF', name='Jabra')
    monkeypatch.setattr('speakerphone.scan', lambda: [device])
    pair = Mock()
    forget = Mock()
    monkeypatch.setattr('speakerphone.pair', pair)
    monkeypatch.setattr('speakerphone.forget', forget)
    assert (await client.get('/admin/bluetooth')).status == 401
    for action in ('scan', 'pair', 'forget'):
        assert (await client.post('/admin/' + action, json=device)).status == 401
    assert (await client.post('/admin/pair', headers=headers, json=device)).status == 400
    pair.assert_not_called()
    assert await (await client.post('/admin/scan', headers=headers, json={})).json() == [device]
    assert (await client.post('/admin/pair', headers=headers, json=device)).status == 200
    pair.assert_called_once_with(device['address'])
    room.speakerphone = Speakerphone(tmp_path)
    state = await (await client.get('/admin/bluetooth', headers=headers)).json()
    assert state['address'] == device['address'] and not state['connected']
    assert (await client.post('/admin/microphone', headers=headers, json={})).status == 409
    assert (await client.post('/session', json=dict(conference=True, code=room.code, sdp=''))).status == 503
    assert not room.devices.opened
    assert (await client.post('/admin/forget', headers=headers, json={})).status == 200
    forget.assert_called_once_with(device['address'])
    assert not Speakerphone(tmp_path).address


def test_reconnect_selects_only_paired_duplex_ports(monkeypatch):
    address = 'AA:BB:CC:DD:EE:FF'
    device = dict(Address=address, Alias='Jabra', Paired=True, Connected=False)
    obj = {'org.bluez.Device1': device, 'org.bluez.Battery1': {'Percentage': 0}}
    monkeypatch.setattr('speakerphone.objects', lambda: {'/headset': obj})
    connect = Mock()
    monkeypatch.setattr('speakerphone.bluez', connect)
    assert refresh(address)[2] is None
    connect.assert_called_once_with('/headset', 'org.bluez.Device1', 'Connect')
    device['Connected'] = True
    profile = dict(name='headset-head-unit', index=9, priority=10)
    params = dict(Profile=[dict(name='a2dp-sink')], EnumProfile=[profile])
    card = dict(props={'api.bluez5.address': address}, params=params)
    graph = [dict(type='PipeWire:Interface:Device', id=8, info=card)]
    for number, kind, serial in [(8, 'Sink', 42), (3, 'Source', 50)]:
        props = {'device.id': number, 'media.class': 'Audio/' + kind, 'object.serial': serial}
        graph.append(dict(type='PipeWire:Interface:Node', info=dict(props=props)))
    monkeypatch.setattr('speakerphone.subprocess.check_output', lambda *args, **kwargs: json.dumps(graph))
    switch = Mock()
    monkeypatch.setattr('speakerphone.subprocess.run', switch)
    assert refresh(address)[2] is None
    assert switch.call_args.args[0] == ['wpctl', 'set-profile', '8', '9']
    params['Profile'] = [profile]
    assert refresh(address)[2] is None
    graph[-1]['info']['props']['device.id'] = 8
    assert refresh(address) == ('Jabra', 0, ('50', '42'), '')


@pytest.mark.asyncio
async def test_install(receiver, tmp_path):
    room, client = receiver
    assert (await client.get('/OpenRooms.pkg')).status == 404
    assert 'Download for Mac' not in await (await client.get('/install')).text()
    (tmp_path / 'OpenRooms.pkg').write_bytes(b'package')
    page = await (await client.get('/install')).text()
    assert 'Download for Mac' in page and room.code not in page and 'test' * 10 not in page
    assert await (await client.get('/OpenRooms.pkg')).read() == b'package'


def bundled_offer(peer):
    offer = SessionDescription.parse(peer.localDescription.sdp)
    for media in offer.media[1:]:
        media.ice = offer.media[0].ice
        media.ice_candidates = []
    return str(offer)


@asynccontextmanager
async def participant():
    peer = RTCPeerConnection(RTCConfiguration(iceServers=[]))
    try:
        yield peer
    finally:
        await peer.close()


@pytest.mark.asyncio
async def test_frozen_screen_releases_room_despite_heartbeats(receiver):
    room, client = receiver
    displayed = asyncio.Event()
    room.display.video.side_effect = lambda image: displayed.set()
    async with participant() as peer:
        source = Source('video')
        video = peer.addTransceiver(source, direction='sendonly')
        video.setCodecPreferences([c for c in RTCRtpSender.getCapabilities('video').codecs if c.mimeType == 'video/H264'])
        await peer.setLocalDescription(await peer.createOffer())
        body = {'code': room.code, 'conference': False, 'sdp': peer.localDescription.sdp}
        answer = await (await client.post('/session', json=body)).json()
        headers = {'Authorization': 'Bearer ' + answer['token']}
        await peer.setRemoteDescription(RTCSessionDescription(sdp=answer['sdp'], type='answer'))
        sender = asyncio.create_task(color_bars(source, 0))
        try:
            await asyncio.wait_for(displayed.wait(), 3)
        finally:
            sender.cancel()
            await asyncio.gather(sender, return_exceptions=True)
        monitor = room.peer.monitor
        for _ in range(5):
            await asyncio.sleep(2)
            if (await client.post('/heartbeat', headers=headers)).status == 403:
                break
        await asyncio.wait_for(asyncio.shield(monitor), 1)
        assert not (await (await client.get('/status')).json())['busy']
        assert room.code != body['code']
        room.display.idle.assert_called_with(room.name, room.code)


@pytest.mark.asyncio
@pytest.mark.parametrize('conference,output', [(False, 'rgb'), (True, 'rgb'), (True, 'direct'), (True, 'failed')])
async def test_hevc_screen(receiver, monkeypatch, conference, output):
    room, client = receiver
    monkeypatch.setattr('media.HEVC_DECODER', 'avdec_h265')
    sender = Peer(SyntheticRoom())
    screen = Gst.parse_bin_from_description(
        'videotestsrc is-live=true pattern=red ! video/x-raw,format=I420,width=640,height=360,framerate=15/1 ! '
        'x265enc speed-preset=ultrafast tune=zerolatency key-int-max=15 option-string=pools=1 ! '
        'rtph265pay config-interval=-1 pt=104 ! capsfilter caps="application/x-rtp,media=video,encoding-name=H265,payload=104,clock-rate=90000"', True)
    sender.pipeline.add(screen)
    pad = sender.rtc.request_pad_simple('sink_0')
    screen.get_static_pad('src').link(pad)
    pad.props.transceiver.props.direction = GstWebRTC.WebRTCRTPTransceiverDirection.SENDONLY
    if conference:
        camera = Gst.Caps.from_string('application/x-rtp,media=video,encoding-name=H264,payload=102,clock-rate=90000')
        sender.rtc.emit('add-transceiver', GstWebRTC.WebRTCRTPTransceiverDirection.RECVONLY, camera)
        sender.send('audio', 2, 111)
    displayed = asyncio.Event()
    room.display.video.side_effect = lambda image: displayed.set() if image[50, 50, 0] > 230 else None
    if output != 'rgb':
        monkeypatch.setattr('media.DIRECT_OUTPUT', 'fakesink name=screen sync=false')
        room.window = Mock()
        room.window.bind.return_value = output == 'direct'
        room.display.direct_video.side_effect = displayed.set
    try:
        async with asyncio.timeout(12):
            sender.pipeline.set_state(Gst.State.PLAYING)
            offer = await sender.negotiate('create-offer', None)
            await sender.negotiate('set-local-description', offer)
            while sender.rtc.props.ice_gathering_state != GstWebRTC.WebRTCICEGatheringState.COMPLETE:
                await asyncio.sleep(.01)
            local = sender.rtc.props.local_description
            body = {'code': room.code, 'conference': conference, 'sdp': local.sdp.as_text()}
            assert (await client.post('/session', json=body)).status == 400
            assert not room.devices.opened
            room.share_4k = True
            room.hevc = probe_hevc()
            assert (await (await client.get('/status')).json())['hevc']
            body['code'] = room.code
            response = await client.post('/session', json=body)
            assert response.status == 200
            answer = await response.json()
            _, sdp = GstSdp.SDPMessage.new_from_text(answer['sdp'])
            remote = GstWebRTC.WebRTCSessionDescription.new(GstWebRTC.WebRTCSDPType.ANSWER, sdp)
            session = room.peer
            await sender.negotiate('set-remote-description', remote)
            if output == 'failed':
                await asyncio.shield(session.monitor)
                assert not room.busy and room.window is None and room.hevc
                assert room.code != body['code']
                return
            await displayed.wait()
            if output == 'direct':
                room.display.video.assert_not_called()
                room.display.direct_video.assert_called_once()
                assert session.video.props.stats['rendered'] > 0
            assert room.devices.opened == conference
            if conference:
                while not sender.video or not sender.video.emit('try-pull-sample', 0):
                    await asyncio.sleep(.01)
                for peer in (sender, room.peer):
                    while not (sink := peer.pipeline.get_by_name('output')) or not sink.emit('try-pull-sample', 0):
                        await asyncio.sleep(.01)
            else:
                screen.set_state(Gst.State.PAUSED)
                monitor = room.peer.monitor
                headers = {'Authorization': 'Bearer ' + answer['token']}
                while not monitor.done():
                    await client.post('/heartbeat', headers=headers)
                    await asyncio.wait({monitor}, timeout=2)
                await monitor
                status = await (await client.get('/status')).json()
                assert not status['busy'] and status['hevc']
    finally:
        await sender.close()


@pytest.mark.asyncio
async def test_audio_loss_and_recovery(receiver, monkeypatch):
    room, client = receiver
    async with participant() as peer:
        video = peer.addTransceiver('video', direction='recvonly')
        video.setCodecPreferences([c for c in RTCRtpSender.getCapabilities('video').codecs
                                   if c.mimeType == 'video/H264'])
        audio = Source('audio')
        peer.addTransceiver(audio)
        await peer.setLocalDescription(await peer.createOffer())
        body = {'code': room.code, 'conference': True, 'sdp': bundled_offer(peer)}
        answer = await (await client.post('/session', json=body)).json()
        headers = {'Authorization': 'Bearer ' + answer['token']}
        await peer.setRemoteDescription(RTCSessionDescription(sdp=answer['sdp'], type='answer'))
        original = StunProtocol.send_data
        packets = 0

        async def lose_every_tenth(protocol, data, addr):
            nonlocal packets
            if data[0] >> 6 == 2 and not 192 <= data[1] <= 223:
                packets += 1
                if packets % 10 == 0:
                    return
            await original(protocol, data, addr)

        async def level():
            response = await client.post('/heartbeat', headers=headers)
            return int(response.headers['X-Room-Video-Level'])

        sender = asyncio.create_task(microphone_frames(Tone(400), audio))
        try:
            async with asyncio.timeout(16):
                assert (await video.receiver.track.recv()).height == 720
                await level()
                monkeypatch.setattr(StunProtocol, 'send_data', lose_every_tenth)
                while packets < 116:
                    await asyncio.sleep(.01)
                assert await level() == 3
                monkeypatch.setattr(StunProtocol, 'send_data', original)
                sink = room.peer.pipeline.get_by_name('output')
                assert sink.get_property('stats')['rendered'] >= 110
                for expected in (3, 3, 2, 2, 2, 1, 1, 1, 0):
                    await asyncio.sleep(.75)
                    assert await level() == expected
                for height in (360, 480, 720):
                    while (await video.receiver.track.recv()).height != height:
                        pass
                assert room.peer.connected
        finally:
            sender.cancel()
            await asyncio.gather(sender, return_exceptions=True)


@pytest.mark.asyncio
@pytest.mark.parametrize('direction', ['sendonly', 'sendrecv', 'recvonly'])
async def test_media(receiver, direction):
    conference = direction != 'sendonly'
    sharing = direction != 'recvonly'
    room, client = receiver
    screen = asyncio.Queue()
    room.display.video.side_effect = lambda image: screen.put_nowait(image.copy())
    speaker = Speaker()
    images = Source('video')
    tasks = [asyncio.create_task(color_bars(images, 0))] if sharing else []
    async with participant() as peer:
        try:
            video = peer.addTransceiver(images if sharing else 'video', direction=direction)
            video.setCodecPreferences([c for c in RTCRtpSender.getCapabilities('video').codecs
                                       if c.mimeType == 'video/H264'])
            if conference:
                audio = Source('audio')
                tasks.append(asyncio.create_task(microphone_frames(Tone(400), audio)))
                voice = peer.addTransceiver(audio)
            await peer.setLocalDescription(await peer.createOffer())
            body = {'code': room.code, 'conference': conference, 'sdp': bundled_offer(peer)}
            response = await client.post('/session', json=body)
            assert response.status == 200
            answer = await response.json()
            for action in ('restart', 'save', 'camera', 'scan', 'pair', 'forget'):
                assert (await client.post('/admin/' + action, json={}, headers={
                    'Authorization': 'Bearer ' + 'test' * 10})).status == 409
            await peer.setRemoteDescription(RTCSessionDescription(sdp=answer['sdp'], type='answer'))
            headers = {'Authorization': 'Bearer ' + answer['token']}
            assert (await client.post('/session', json=body)).status == 409
            assert (await client.delete('/session', headers={'Authorization': 'Bearer x'})).status == 403
            assert (await client.post('/heartbeat', headers=headers)).status == 204
            async with asyncio.timeout(6):
                if sharing:
                    frame = await screen.get()
                    assert frame[50, 50, 0] > 230 and frame[50, 200, 0] < 20
                assert room.devices.opened == conference
                if conference:
                    tasks.append(asyncio.create_task(playback(voice.receiver.track, speaker)))
                    frame = (await video.receiver.track.recv()).to_ndarray(format='rgb24')
                    assert frame[50, 50, 1] > 230 and frame[50, 1000, 1] < 20
                    output = Speaker()
                    for _ in range(4):
                        sample = None
                        while not sample:
                            sink = room.peer.pipeline.get_by_name('output')
                            sample = sink.emit('try-pull-sample', 0) if sink else None
                            await asyncio.sleep(.005)
                        with sample.get_buffer().map(Gst.MapFlags.READ) as mapped:
                            output.write(mapped.data)
                        incoming = await output.tones.get()
                        outgoing = await speaker.tones.get()
                    assert (incoming, outgoing) == (400, 900)
                    if not sharing:
                        room.display.video.assert_not_called()
                    room.deadline = 0
                    if sharing:
                        assert (await client.post('/heartbeat', headers=headers)).status == 403
                    else:
                        await room.tick()
                else:
                    assert (await client.delete('/session', headers=headers)).status == 204
            assert room.peer is None
            assert not (await (await client.get('/status')).json())['busy']
            assert (await client.post('/heartbeat', headers=headers)).status == 403
            assert (await client.post('/session', json=body)).status == 403
        finally:
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)
