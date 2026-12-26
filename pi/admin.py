import asyncio
import hmac
import importlib.util
import os
import re
import subprocess
import time
from pathlib import Path
from tempfile import NamedTemporaryFile

from aiohttp import web

from speakerphone import FAILURES

SENTRY_DSN = os.getenv('OPENROOMS_SENTRY_DSN', '')


def hardware():
    cameras = {}
    aliases = {path.resolve(): path for path in Path('/dev/v4l/by-id').glob('*-video-index0')}
    for path in sorted(Path('/sys/class/video4linux').glob('video*')):
        if (path / 'index').read_text().strip() == '0':
            node = Path('/dev') / path.name
            cameras[str(aliases.get(node, node))] = (path / 'name').read_text().strip() + ' · ' + path.name
    result = {'CAMERA': cameras, 'AUDIO': {}, 'SPEAKER': {}}
    for card in Path('/proc/asound').glob('card[0-9]*'):
        name = (card / 'id').read_text().strip()
        for pcm in card.glob('pcm*'):
            device = pcm.name[3:-1]
            key = 'AUDIO' if pcm.name.endswith('c') else 'SPEAKER'
            result[key][f'plughw:CARD={name},DEV={device}'] = f'{name} · {device}'
    return result


def signal(interface):
    try:
        for line in Path('/proc/net/wireless').read_text().splitlines():
            if line.strip().startswith(interface + ':'):
                return line.split()[3].rstrip('.') + ' dBm'
    except OSError:
        pass
    return None


def check_device(device, settings, ports):
    commands = {
        'camera': ['ffmpeg', '-nostdin', '-loglevel', 'error', '-f', 'v4l2', '-input_format', 'mjpeg',
                   '-framerate', '30', '-video_size', settings['CAMERA_SIZE'], '-i', settings['CAMERA'],
                   '-frames:v', '1', '-f', 'null', '-'],
        'microphone': ['arecord', '-q', '-D', settings['AUDIO'], '-d', '2', '-r', '48000', '-c', '1',
                       '-f', 'S16_LE', '-t', 'raw'],
        'speaker': ['speaker-test', '-D', settings['SPEAKER'], '-t', 'sine', '-f', '440', '-c', '1', '-l', '1'],
    }
    if ports:
        props = 'stream-properties=props,node.dont-fallback=(string)true,node.dont-reconnect=(string)true'
        commands['microphone'] = ['gst-launch-1.0', '-q', 'pipewiresrc', 'target-object=' + ports[0], props,
                                  '!', 'audioconvert', '!', 'audioresample', '!', 'audio/x-raw,rate=48000',
                                  '!', 'audiobuffersplit', 'output-buffer-duration=1/10', '!', 'identity',
                                  'eos-after=21', '!', 'fakesink']
        commands['speaker'] = ['gst-launch-1.0', '-q', 'audiotestsrc', 'num-buffers=48', 'volume=0.1',
                               '!', 'audioconvert', '!', 'audioresample', '!', 'pipewiresink',
                               'target-object=' + ports[1], props]
    try:
        subprocess.run(commands[device], check=True, timeout=7, stdout=subprocess.DEVNULL)
    except (OSError, subprocess.SubprocessError):
        raise web.HTTPBadRequest(text=f'Could not test the {device}. Check the device and try again.')


def add_pages(app, room, config, settings):
    settings['SHARE_ERROR_REPORTS'] = 'yes' if os.getenv('SHARE_ERROR_REPORTS') == 'yes' else 'no'
    reporting_available = bool(SENTRY_DSN) and importlib.util.find_spec('sentry_sdk') is not None
    key = (config / 'admin.key').read_text().strip()
    if len(key) < 32:
        raise ValueError('Invalid admin key. Run the installer again.')
    package = config / 'OpenRooms.pkg'
    headers = {'Cache-Control': 'no-store', 'X-Frame-Options': 'DENY', 'Referrer-Policy': 'no-referrer',
               'Content-Security-Policy': "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'; base-uri 'none'; form-action 'none'"}

    async def page(request):
        if request.path == '/install':
            link = ('<a href="/OpenRooms.pkg">Download for Mac</a>' if package.is_file() else
                    '<strong>Ask your administrator to add the Mac installer to this room.</strong>')
            html = Path(__file__).with_name('install.html').read_text().replace('INSTALLER', link)
        else:
            html = Path(__file__).with_name('admin.html').read_text()
        return web.Response(text=html, content_type='text/html', headers=headers)

    async def download(request):
        if not package.is_file():
            raise web.HTTPNotFound()
        return web.FileResponse(package, headers={'Content-Disposition': 'attachment; filename="OpenRooms.pkg"'})

    async def admin(request):
        if not hmac.compare_digest(request.headers.get('Authorization', '').encode(), f'Bearer {key}'.encode()):
            raise web.HTTPUnauthorized(text='Check the admin key from the Pi installer.')
        if request.method == 'GET':
            updates = room.updater.status() if room.updater else None
            if request.path == '/admin/bluetooth':
                return web.json_response(dict(room.speakerphone.status(room.busy), updates=updates), headers=headers)
            return web.json_response(dict(settings=settings, devices=hardware(), busy=room.busy, updates=updates,
                                          reportingAvailable=reporting_available,
                                          signal=signal(settings['INTERFACE']), package=package.is_file()), headers=headers)
        if request.content_type != 'application/json':
            raise web.HTTPUnsupportedMediaType()
        try:
            values = await request.json()
        except ValueError:
            raise web.HTTPBadRequest()
        if room.busy:
            raise web.HTTPConflict(text='The room is in use. Try again when it’s available.')
        action = request.match_info['action']
        if action in ('save', 'restart', 'update') and room.updater and room.updater.verifying:
            raise web.HTTPConflict(text='The room is verifying the update. Try again in 15 seconds.')
        if action in ('schedule', 'check', 'update') and room.updater:
            updater = room.updater
            if action == 'schedule':
                try:
                    updater.configure(values)
                except ValueError as error:
                    raise web.HTTPBadRequest(text=str(error))
            else:
                if updater.running:
                    raise web.HTTPConflict(text='An update check is already running.')
                if await updater.check(install=action == 'update', manual=True):
                    return web.Response(status=202)
                if action == 'update' and updater.available and not updater.error:
                    raise web.HTTPConflict(text='Room activity interrupted the update. Try again when the room is free.')
            return web.json_response(updater.status(), headers=headers)
        if action == 'save':
            if not isinstance(values, dict) or values.keys() != settings.keys() or not all(
                    isinstance(v, str) and v.isprintable() for v in values.values()):
                raise web.HTTPBadRequest(text='Use plain text for room settings.')
            name = values['NAME'].strip()
            if not name or name.startswith('-') or len(name.encode()) > 63 or '.' in name or '\\' in name:
                raise web.HTTPBadRequest(text='Use a short name without dots, backslashes or a leading dash.')
            values['NAME'] = name
            url = values['INSTALL_URL']
            if url and not re.fullmatch(r'https://[A-Za-z0-9.-]+(?::[0-9]{1,5})?(?:/[A-Za-z0-9._~/-]*)?', url):
                raise web.HTTPBadRequest(text='Use an HTTPS link without a query string.')
            if (len(url) > 120 or values['INTERFACE'] != settings['INTERFACE']
                    or values['CAMERA_SIZE'] not in ('1280x720', '1920x1080')
                    or values['SHARE_4K'] not in ('yes', 'no')
                    or values['SHARE_ERROR_REPORTS'] not in ('yes', 'no')
                    or (values['SHARE_ERROR_REPORTS'] == 'yes' and not reporting_available)
                    or any(values[k] != settings[k] and values[k] not in options for k, options in hardware().items())):
                raise web.HTTPBadRequest(text='Check the settings and refresh to see connected devices.')
            with NamedTemporaryFile('w', dir=config, delete=False) as temp:
                for field, value in values.items():
                    escaped = value.replace('\\', '\\\\').replace('"', '\\"')
                    temp.write(f'{field}="{escaped}"\n')
            os.replace(temp.name, config / 'room.env')
        elif action in ('camera', 'microphone', 'speaker', 'scan', 'pair', 'forget'):
            if not isinstance(values, dict):
                raise web.HTTPBadRequest()
            room.maintenance = True
            room.changed.set()
            try:
                phone = room.speakerphone
                if action in ('scan', 'pair', 'forget'):
                    room.display.testing(room.name, 'Bluetooth connection')
                    try:
                        result = await phone.change(action, values.get('address'))
                    except FAILURES:
                        raise web.HTTPBadRequest(text='Check Bluetooth on the Pi and scan again with the speakerphone in pairing mode.')
                    return web.json_response(result, headers=headers)
                if action != 'camera' and phone.address and not phone.ports:
                    raise web.HTTPConflict(text='Wait for the speakerphone to reconnect.')
                room.display.testing(room.name, action)
                await asyncio.to_thread(check_device, action, settings, phone.ports)
            finally:
                room.maintenance = False
                room.idle_since = time.monotonic()
                room.rotate()
                room.changed.set()
            return web.Response(status=204)
        elif action != 'restart':
            raise web.HTTPNotFound()
        room.maintenance = True
        room.restart.set()
        return web.Response(status=202)

    app.add_routes([web.get('/', page), web.get('/admin', page), web.get('/install', page),
                    web.get('/OpenRooms.pkg', download), web.get('/admin/settings', admin),
                    web.get('/admin/bluetooth', admin),
                    web.post('/admin/{action}', admin)])
