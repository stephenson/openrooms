import argparse
import asyncio
import hashlib
import hmac
import logging
import os
import secrets
import socket
import ssl
import time
from collections import deque
from contextlib import suppress
from pathlib import Path

import ifaddr
from aiohttp import web
from zeroconf import ServiceInfo
from zeroconf.asyncio import AsyncZeroconf

import updates
from admin import SENTRY_DSN, add_pages
from display import Display
from media import Devices, Peer, probe_hevc
from speakerphone import Speakerphone
from wayland import WaylandWindow


def error_report(event, hint):
    report = {key: event[key] for key in ('event_id', 'timestamp', 'platform', 'level', 'release') if key in event}
    if exceptions := event.get('exception', {}).get('values'):
        for exception in exceptions:
            exception.pop('value', None)
            exception.pop('mechanism', None)
            for frame in exception.get('stacktrace', {}).get('frames', []):
                frame.pop('abs_path', None)
                frame['filename'] = Path(frame.get('filename') or '').name
        report['exception'] = {'values': exceptions}
    elif (record := hint.get('log_record')) and getattr(record, 'failure', None) in ('media', 'update'):
        report['message'] = f'Room {record.failure} failed'
    else:
        return None
    return report


def start_reporting():
    if os.getenv('SHARE_ERROR_REPORTS') != 'yes' or not SENTRY_DSN:
        return
    try:
        import sentry_sdk
        from sentry_sdk.integrations.atexit import AtexitIntegration
        from sentry_sdk.integrations.excepthook import ExcepthookIntegration
        from sentry_sdk.integrations.logging import LoggingIntegration

        version_file = Path(__file__).with_name('VERSION')
        version = version_file.read_text().strip() if version_file.exists() else 'dev'
        sentry_sdk.init(dsn=SENTRY_DSN, release=f'openrooms-pi@{version}', default_integrations=False,
                        integrations=[AtexitIntegration(), ExcepthookIntegration(), LoggingIntegration(level=None)],
                        include_local_variables=False, include_source_context=False, send_default_pii=False,
                        auto_session_tracking=False, before_send=error_report)
    except (ImportError, OSError, ValueError):
        logging.warning('Sentry unavailable. Check the DSN and install python3-sentry-sdk.')


class Room:
    def __init__(self, name, display, devices):
        self.name = name
        self.display = display
        self.devices = devices
        self.speakerphone = None
        self.updater = None
        self.attempts = deque()
        self.peer = None
        self.closing = False
        self.token = None
        self.changed = asyncio.Event()
        self.restart = asyncio.Event()
        self.maintenance = False
        self.idle_since = time.monotonic()
        self.share_4k = False
        self.hevc = False
        self.window = None
        self.code = None
        self.rotate()

    def rotate(self):
        previous = self.code
        while self.code == previous:
            self.code = f'{secrets.randbelow(1_000_000):06d}'
        self.deadline = time.monotonic() + 120
        self.display.idle(self.name, self.code)

    @property
    def busy(self):
        return self.peer is not None or self.maintenance

    async def status(self, request):
        return web.json_response({'name': self.name, 'busy': self.busy, 'share4K': self.share_4k,
                                  'hevc': self.hevc}, headers={'Cache-Control': 'no-store'})

    async def connect(self, request):
        if request.content_type != 'application/json':
            raise web.HTTPUnsupportedMediaType()
        try:
            body = await request.json()
        except ValueError:
            raise web.HTTPBadRequest()
        if (not isinstance(body, dict) or not isinstance(body.get('conference'), bool)
                or not isinstance(body.get('sdp'), str) or not isinstance(body.get('code'), str)):
            raise web.HTTPBadRequest()
        if self.busy:
            raise web.HTTPConflict()
        now = time.monotonic()
        while self.attempts and self.attempts[0] < now - 60:
            self.attempts.popleft()
        if len(self.attempts) >= 5:
            raise web.HTTPTooManyRequests()
        if now >= self.deadline or not hmac.compare_digest(body['code'].encode(), self.code.encode()):
            self.attempts.append(now)
            raise web.HTTPForbidden()

        conference = body['conference']
        bluetooth = bool(conference and self.speakerphone and self.speakerphone.address)
        if bluetooth and not self.speakerphone.ports:
            raise web.HTTPServiceUnavailable(text='The room speakerphone is reconnecting.')
        peer = self.peer = Peer(self.devices, bluetooth)
        self.changed.set()
        self.deadline = now + 15
        self.display.connecting(self.name)

        try:
            async with asyncio.timeout(10):
                try:
                    answer = await peer.answer(body['sdp'], conference, self.hevc)
                except ValueError as error:
                    raise web.HTTPBadRequest() from error
                if peer is not self.peer or self.closing:
                    raise web.HTTPConflict()
                if peer.hevc and self.window:
                    peer.direct = self.window, self.display.video_area(conference)
                self.display.connected(self.name, conference, peer.sharing)
                if bluetooth:
                    self.speakerphone.start()
                peer.monitor = asyncio.create_task(peer.watch(self.display, self.release))
        except BaseException:
            await self.release(peer)
            raise
        self.token = secrets.token_urlsafe(32)
        self.deadline = time.monotonic() + 8
        return web.json_response({'sdp': answer, 'token': self.token},
                                 headers={'Cache-Control': 'no-store'})

    async def control(self, request):
        auth = request.headers.get('Authorization', '')
        if not self.token or not hmac.compare_digest(auth.encode(), f'Bearer {self.token}'.encode()):
            raise web.HTTPForbidden()
        now = time.monotonic()
        if now >= self.deadline:
            await self.release(self.peer)
            raise web.HTTPForbidden()
        if request.method == 'DELETE':
            await self.release(self.peer)
        elif self.peer.connected:
            self.deadline = now + 8
            return web.Response(status=204, headers={'X-Room-Video-Level': str(self.peer.adapt())})
        return web.Response(status=204)

    async def release(self, peer):
        if not peer or peer is not self.peer or self.closing:
            return
        self.closing = True
        self.token = None
        self.deadline = float('inf')
        if peer.bluetooth:
            self.speakerphone.stop()
        await peer.close()
        if peer.hevc_failed and peer.direct:
            logging.warning('Direct video failed. Using RGB rendering until restart.')
            self.window = None
        elif peer.hevc_failed:
            logging.warning('HEVC screen failed. Using H.264 until the receiver restarts.')
            self.hevc = False
        self.peer = None
        self.closing = False
        self.idle_since = time.monotonic()
        self.rotate()
        self.changed.set()

    async def tick(self):
        if not self.maintenance and time.monotonic() >= self.deadline:
            if self.peer:
                await self.release(self.peer)
            else:
                self.rotate()

    async def announce(self, address, port):
        service = '_openrooms._tcp.local.'
        host = socket.gethostname().split('.')[0] + '.local.'

        def info():
            properties = {'busy': '1' if self.busy else '0', 'revision': str(time.monotonic_ns())}
            return ServiceInfo(service, f'{self.name}.{service}', server=host, port=port,
                               parsed_addresses=[address], properties=properties)

        async with AsyncZeroconf(interfaces=[address]) as discovery:
            broadcast = await discovery.async_register_service(info())
            while True:
                await broadcast
                await self.changed.wait()
                self.changed.clear()
                broadcast = await discovery.async_update_service(info())

    def app(self):
        app = web.Application(client_max_size=65536)
        app.add_routes([web.get('/status', self.status), web.post('/session', self.connect),
                        web.post('/heartbeat', self.control), web.delete('/session', self.control)])
        return app


def address_for(interface):
    return next((ip.ip for adapter in ifaddr.get_adapters() if adapter.name == interface
                 for ip in adapter.ips if ip.is_IPv4 and not ip.ip.startswith('169.254.')), None)


async def serve(args):
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(args.cert, args.key)
    host = socket.gethostname().split('.')[0]
    install_url = os.getenv('INSTALL_URL', '')
    leaf = Path(args.cert).read_text().split('-----END CERTIFICATE-----', 1)[0] + '-----END CERTIFICATE-----'
    digest = hashlib.sha256(ssl.PEM_cert_to_DER_cert(leaf)).hexdigest().upper()
    room_id = ' '.join(digest[i:i + 4] for i in range(0, 20, 4))
    display = Display(install_url or f'https://{host}.local:{args.port}/install', room_id)
    display.offline(args.name)
    while not (address := address_for(args.interface)):
        if not display.poll():
            return
        await asyncio.sleep(1)
    speaker = os.getenv('SPEAKER') or args.audio
    room = Room(args.name, display, Devices(args.camera, args.audio, args.camera_size, speaker))
    room.share_4k = os.getenv('SHARE_4K') == 'yes'
    if room.share_4k:
        room.hevc = await asyncio.to_thread(probe_hevc)
        if not room.hevc:
            logging.warning('4K hardware HEVC check failed. Using H.264.')
        else:
            window = WaylandWindow.current()
            if window and await asyncio.to_thread(probe_hevc, window):
                room.window = window
                logging.info('HEVC output: Wayland DMA-BUF')
            else:
                logging.info('HEVC output: RGB')
    app = room.app()
    if root := os.getenv('ROOMS_ROOT'):
        room.updater = updates.Updater(room, Path(root))
    room.speakerphone = Speakerphone(Path(args.key).parent)
    add_pages(app, room, Path(args.key).parent, dict(
        NAME=args.name, INTERFACE=args.interface, CAMERA=args.camera, AUDIO=args.audio, SPEAKER=speaker,
        CAMERA_SIZE=args.camera_size, SHARE_4K='yes' if room.share_4k else 'no', INSTALL_URL=install_url))
    server = web.AppRunner(app, handle_signals=True, access_log=None)
    await server.setup()
    await web.TCPSite(server, address, args.port, ssl_context=tls).start()
    discovery = asyncio.create_task(room.announce(address, args.port))
    bluetooth = asyncio.create_task(room.speakerphone.monitor(room))
    updater = asyncio.create_task(room.updater.monitor()) if room.updater else None
    next_check = time.monotonic() + 2
    try:
        while not room.restart.is_set() and display.poll():
            if time.monotonic() >= next_check:
                if address_for(args.interface) != address:
                    break
                next_check = time.monotonic() + 2
            if discovery.done():
                discovery.result()
            if bluetooth.done():
                bluetooth.result()
            await room.tick()
            await asyncio.sleep(0.05)
    finally:
        if updater:
            updater.cancel()
            with suppress(asyncio.CancelledError):
                await updater
        discovery.cancel()
        bluetooth.cancel()
        with suppress(asyncio.CancelledError):
            await bluetooth
        await room.release(room.peer)
        await server.cleanup()
        with suppress(asyncio.CancelledError):
            await discovery


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--name', required=True)
    parser.add_argument('--interface', default='wlan0')
    parser.add_argument('--port', type=int, default=8443)
    parser.add_argument('--cert', required=True)
    parser.add_argument('--key', required=True)
    parser.add_argument('--camera', default='/dev/video0')
    parser.add_argument('--camera-size', choices=['1280x720', '1920x1080'], default='1280x720')
    parser.add_argument('--audio', required=True)
    logging.basicConfig(level=logging.INFO)
    args = parser.parse_args()
    start_reporting()
    asyncio.run(serve(args))
