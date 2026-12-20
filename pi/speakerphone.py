import asyncio
import json
import logging
import re
import subprocess
import time
from contextlib import suppress

from gi.repository import Gio, GLib

from media import Gst


DEVICE = 'org.bluez.Device1'
ADAPTER = 'org.bluez.Adapter1'
ADDRESS = re.compile(r'(?:[0-9A-F]{2}:){5}[0-9A-F]{2}')
FAILURES = (GLib.Error, OSError, subprocess.SubprocessError, ValueError)


def bluez(path, interface, method, args=None, bus=None):
    if bus is None:
        bus = Gio.bus_get_sync(Gio.BusType.SYSTEM, None)
    return bus.call_sync('org.bluez', path, interface, method, args, None,
                         Gio.DBusCallFlags.NONE, 10000, None).unpack()


def objects():
    return bluez('/', 'org.freedesktop.DBus.ObjectManager', 'GetManagedObjects')[0]


def scan():
    adapter = next((path for path, obj in objects().items() if obj.get(ADAPTER, {}).get('Powered')), None)
    if not adapter:
        raise ValueError('Bluetooth is off')
    bus = Gio.bus_get_sync(Gio.BusType.SYSTEM, None)
    bluez(adapter, ADAPTER, 'StartDiscovery', bus=bus)
    try:
        time.sleep(8)
        found = []
        for path, obj in objects().items():
            device = obj.get(DEVICE, {})
            if device.get('Adapter') != adapter or ('RSSI' not in device and not device.get('Paired')):
                continue
            if (device.get('Class', 0) & 0x1f00 == 0x400 or
                    any(uuid.startswith(('00001108-', '0000111e-')) for uuid in device.get('UUIDs', []))):
                found.append(dict(address=device['Address'], name=device['Alias']))
        return found
    finally:
        bluez(adapter, ADAPTER, 'StopDiscovery', bus=bus)


def lookup(address):
    for path, obj in objects().items():
        if obj.get(DEVICE, {}).get('Address') == address:
            return path, obj
    return None, {}


def pair(address):
    path, obj = lookup(address)
    if not path:
        raise ValueError('Device out of range')
    if not obj[DEVICE]['Paired']:
        subprocess.run(['bluetoothctl', '--agent', 'NoInputNoOutput', 'pair', address],
                       check=True, timeout=30, stdout=subprocess.DEVNULL)
    if not lookup(address)[1].get(DEVICE, {}).get('Paired'):
        raise ValueError('Pairing failed')
    bluez(path, 'org.freedesktop.DBus.Properties', 'Set',
          GLib.Variant('(ssv)', (DEVICE, 'Trusted', GLib.Variant('b', True))))


def forget(address):
    path, obj = lookup(address)
    if path:
        bluez(obj[DEVICE]['Adapter'], ADAPTER, 'RemoveDevice', GLib.Variant('(o)', (path,)))


def audio_ports(address):
    graph = json.loads(subprocess.check_output(['pw-dump'], timeout=4))
    card = next((item for item in graph if item['type'] == 'PipeWire:Interface:Device'
                 and item['info']['props'].get('api.bluez5.address') == address), None)
    if not card:
        return None
    params = card['info']['params']
    if not any(p['name'].startswith('headset-head-unit') for p in params.get('Profile', [])):
        profiles = [p for p in params.get('EnumProfile', []) if p['name'].startswith('headset-head-unit')
                    and p.get('available') != 'no']
        if profiles:
            best = max(profiles, key=lambda p: p.get('priority', 0))
            subprocess.run(['wpctl', 'set-profile', str(card['id']), str(best['index'])], check=True, timeout=4)
        return None
    ports = {}
    for item in graph:
        if item['type'] != 'PipeWire:Interface:Node':
            continue
        props = item['info']['props']
        if (str(props.get('device.id')) == str(card['id']) and not props.get('node.hidden')
                and not props.get('api.bluez5.internal')):
            ports[props.get('media.class')] = str(props['object.serial'])
    if 'Audio/Source' in ports and 'Audio/Sink' in ports:
        return ports['Audio/Source'], ports['Audio/Sink']


def refresh(address):
    path, obj = lookup(address)
    device = obj.get(DEVICE, {})
    if not device.get('Paired'):
        return address, None, None, 'Pairing lost. Forget the speakerphone and pair it again.'
    if not device['Connected']:
        with suppress(GLib.Error):
            bluez(path, DEVICE, 'Connect')
        return device['Alias'], None, None, 'Reconnecting. Check that the speakerphone is on and nearby.'
    ports = audio_ports(address)
    battery = obj.get('org.bluez.Battery1', {}).get('Percentage')
    return device['Alias'], battery, ports, '' if ports else 'Waiting for a hands-free microphone and speaker.'


class Speakerphone:
    def __init__(self, config):
        self.path = config / 'speakerphone'
        self.address = self.path.read_text().strip() if self.path.exists() else ''
        self.name = self.address
        self.battery = self.ports = self.bridge = None
        self.error = ''
        self.nearby = {}
        self.lock = asyncio.Lock()

    def status(self, busy):
        return dict(address=self.address, name=self.name, connected=bool(self.ports), battery=self.battery,
                    error=self.error, busy=busy)

    async def change(self, action, address):
        async with self.lock:
            if action == 'scan':
                self.nearby = {}
                found = await asyncio.to_thread(scan)
                self.nearby = {item['address']: item['name'] for item in found}
                self.scanned = time.monotonic()
                return found
            if action == 'pair':
                if (self.address or not isinstance(address, str) or not ADDRESS.fullmatch(address)
                        or address not in self.nearby or time.monotonic() - self.scanned > 120):
                    raise ValueError('Scan again')
                await asyncio.to_thread(pair, address)
                temp = self.path.with_suffix('.tmp')
                temp.write_text(address)
                temp.replace(self.path)
                self.address, self.name = address, self.nearby[address]
            elif self.address:
                await asyncio.to_thread(forget, self.address)
                self.path.unlink(missing_ok=True)
                self.address = self.name = ''
            self.nearby = {}
            self.battery = self.ports = None
            self.error = ''
            return self.status(False)

    def stop(self):
        if self.bridge:
            self.bridge.set_state(Gst.State.NULL)
            self.bridge = None

    def start(self):
        if not self.ports or self.bridge:
            return
        self.bridge = Gst.parse_launch(
            'pipewiresrc name=mic ! audioconvert ! audioresample ! audio/x-raw,format=S16LE,rate=48000,channels=1 ! '
            'interaudiosink channel=rooms-mic sync=false async=false '
            'interaudiosrc channel=rooms-out buffer-time=80000000 latency-time=20000000 period-time=10000000 ! '
            'audio/x-raw,format=S16LE,rate=48000,channels=1 ! audioconvert ! audioresample ! '
            'pipewiresink name=speaker sync=false async=false')
        for name, port in zip(('mic', 'speaker'), self.ports):
            node = self.bridge.get_by_name(name)
            node.props.target_object = port
            node.props.stream_properties = Gst.Structure.new_from_string(
                'props,node.dont-fallback=(string)true,node.dont-reconnect=(string)true')
        if self.bridge.set_state(Gst.State.PLAYING) == Gst.StateChangeReturn.FAILURE:
            self.stop()
            self.error = 'Could not open the speakerphone. Retrying.'
            self.ports = None

    async def monitor(self, room):
        while True:
            if self.address:
                async with self.lock:
                    if not self.address:
                        continue
                    try:
                        self.name, self.battery, ports, self.error = await asyncio.to_thread(refresh, self.address)
                    except (*FAILURES, KeyError, TypeError) as error:
                        logging.warning('Bluetooth unavailable: %s', error)
                        self.battery = ports = None
                        self.error = 'Check Bluetooth and PipeWire on the Pi. Retrying.'
                    if self.bridge and (ports != self.ports or self.bridge.get_bus().pop_filtered(
                            Gst.MessageType.ERROR | Gst.MessageType.EOS)):
                        self.stop()
                    self.ports = ports
                    if room.peer and room.token and room.peer.bluetooth:
                        self.start()
            await asyncio.sleep(3)
