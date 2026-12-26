import asyncio
import logging
import time
from dataclasses import dataclass

import gi
import numpy as np

for library in ('Gst', 'GstSdp', 'GstWebRTC', 'GstVideo'):
    gi.require_version(library, '1.0')
from gi.repository import GLib, Gst, GstSdp, GstVideo, GstWebRTC

Gst.init(None)

HEVC_DECODER = 'v4l2slh265dec'
HEVC_INPUT = 'rtph265depay request-keyframe=true wait-for-keyframe=true ! h265parse'
SCREEN_OUTPUT = 'videoconvert n-threads=3 ! video/x-raw,format=RGB ! appsink name=screen sync=false max-buffers=1 drop=true'
DIRECT_OUTPUT = ('video/x-raw(memory:DMABuf),format=DMA_DRM ! '
                 'waylandsink name=screen sync=false enable-last-sample=false')


def probe_hevc(window=None):
    if not Gst.ElementFactory.find(HEVC_DECODER):
        return False
    output = DIRECT_OUTPUT if window else SCREEN_OUTPUT
    pattern = 'black' if window else 'red'
    try:
        pipeline = Gst.parse_launch(
            f'videotestsrc num-buffers=1 pattern={pattern} ! video/x-raw,format=I420,width=3840,height=2160,framerate=30/1 ! '
            'x265enc speed-preset=ultrafast tune=zerolatency option-string=pools=1 ! rtph265pay ! '
            f'{HEVC_INPUT} ! {HEVC_DECODER} ! {output}')
    except GLib.Error as error:
        logging.warning('HEVC unavailable: %s', error)
        return False
    try:
        sink = pipeline.get_by_name('screen')
        if window and not window.bind(sink, (0, 0, 16, 9)):
            return False
        pipeline.set_state(Gst.State.PLAYING)
        if window:
            msg = pipeline.get_bus().timed_pop_filtered(5 * Gst.SECOND, Gst.MessageType.ERROR | Gst.MessageType.EOS)
            return bool(msg and msg.type == Gst.MessageType.EOS and sink.props.stats['rendered'])
        sample = sink.emit('try-pull-sample', 5 * Gst.SECOND)
        if not sample:
            return False
        red, green, blue = sample.get_buffer().extract_dup(0, 3)
        return red > 200 and green < 50 and blue < 50
    finally:
        pipeline.set_state(Gst.State.NULL)


@dataclass
class Devices:
    camera: str
    microphone: str
    camera_size: str
    speaker: str

    def capture(self, kind):
        if kind == 'audio':
            return 'alsasrc name=input buffer-time=60000 latency-time=10000', self.microphone
        width, height = map(int, self.camera_size.split('x'))
        return (f'v4l2src name=input ! image/jpeg,width={width},height={height},framerate=30/1 ! jpegdec',
                self.camera)

    def output(self):
        return 'alsasink name=output buffer-time=80000 latency-time=10000 sync=false', self.speaker


class Peer:
    def __init__(self, devices, bluetooth=False):
        self.bluetooth = bluetooth
        self.devices = devices
        self.pipeline = Gst.Pipeline.new(None)
        self.rtc = Gst.ElementFactory.make('webrtcbin')
        self.rtc.set_property('bundle-policy', 'max-bundle')
        self.rtc.set_property('latency', 80)
        self.pipeline.add(self.rtc)
        self.pad_handler = self.rtc.connect('pad-added', self.receive)
        self.buffers = []
        self.rtp = self.rtc.get_by_name('rtpbin')
        self.buffer_handler = self.rtp.connect('new-jitterbuffer', self.jitter)
        self.video = None
        self.direct = None
        self.camera = None
        self.monitor = None
        self.hevc = False
        self.hevc_failed = False
        self.level = 0
        self.clean = 0

    def jitter(self, rtp, buffer, session, ssrc):
        buffer.set_property('do-lost', True)
        self.buffers.append((buffer, 0, 0))

    def adapt(self):
        pushed = lost = 0
        for i, (buffer, previous, missing) in enumerate(self.buffers):
            stats = buffer.props.stats
            pushed += stats['num-pushed'] - previous
            lost += stats['num-lost'] - missing
            self.buffers[i] = buffer, stats['num-pushed'], stats['num-lost']
        if pushed + lost < 20:
            return self.level
        loss = lost / (pushed + lost)
        target = 3 if loss >= .08 else 2 if loss >= .04 else 1 if loss >= .015 else 0
        self.clean = self.clean + 1 if target < self.level else 0
        if target > self.level or self.clean >= 3:
            self.level = max(self.level - 1, target)
            self.clean = 0
            if self.camera:
                width, original_height = map(int, self.devices.camera_size.split('x'))
                height = min(original_height, (1080, 720, 480, 360)[self.level])
                width = round(width * height / original_height / 2) * 2
                rate = (30, 24, 15, 5)[self.level]
                self.camera.get_by_name('encoder').props.bitrate = (2500, 1400, 650, 220)[self.level]
                self.camera.get_by_name('quality').props.caps = Gst.Caps.from_string(
                    f'video/x-raw,format=I420,width={width},height={height},framerate={rate}/1')
        return self.level

    @property
    def connected(self):
        return self.rtc.props.connection_state == GstWebRTC.WebRTCPeerConnectionState.CONNECTED

    def send(self, kind, index, pt):
        if self.bluetooth and kind == 'audio':
            source = ('interaudiosrc channel=rooms-mic buffer-time=80000000 latency-time=20000000 period-time=10000000 '
                      '! audio/x-raw,format=S16LE,channels=1,rate=48000')
            device = None
        else:
            source, device = self.devices.capture(kind)
        if kind == 'audio':
            chain = ('audioconvert ! audioresample ! audio/x-raw,channels=1,rate=48000 ! '
                     'opusenc frame-size=20 audio-type=voice bitrate=32000 inband-fec=true '
                     'packet-loss-percentage=10 ! rtpopuspay')
        else:
            chain = ('queue leaky=downstream max-size-buffers=2 ! videoconvert ! videoscale ! '
                     'videorate drop-only=true ! capsfilter name=quality caps-change-mode=delayed caps=video/x-raw,format=I420 ! '
                     'x264enc name=encoder speed-preset=ultrafast tune=zerolatency key-int-max=30 bitrate=2500 ! '
                     'video/x-h264,profile=baseline ! rtph264pay config-interval=-1')
        codec = 'OPUS,clock-rate=48000,encoding-params=(string)2' if kind == 'audio' else 'H264,clock-rate=90000'
        caps = f'application/x-rtp,media={kind},encoding-name={codec},payload={pt}'
        branch = Gst.parse_bin_from_description(f'{source} ! {chain} pt={pt} ! capsfilter caps="{caps}"', True)
        if device:
            branch.get_by_name('input').props.device = device
        if kind == 'video':
            self.camera = branch
        self.pipeline.add(branch)
        pad = self.rtc.request_pad_simple(f'sink_{index}')
        branch.get_static_pad('src').link(pad)

    def receive(self, rtc, pad):
        if pad.direction != Gst.PadDirection.SRC:
            return
        codec = pad.get_current_caps()[0].get_string('encoding-name')
        if codec == 'OPUS':
            if self.bluetooth:
                sink, device = 'interaudiosink channel=rooms-out sync=false async=false', None
            else:
                sink, device = self.devices.output()
            chain = ('rtpopusdepay ! opusdec plc=true use-inband-fec=true ! audioconvert ! '
                     'audioresample ! audio/x-raw,format=S16LE,rate=48000,channels=1 ! ' + sink)
        elif codec == ('H265' if self.hevc else 'H264'):
            device = None
            decoder = (f'{HEVC_INPUT} ! {HEVC_DECODER}'
                       if self.hevc else 'rtph264depay request-keyframe=true ! h264parse ! avdec_h264')
            chain = f'{decoder} ! {DIRECT_OUTPUT if self.direct else SCREEN_OUTPUT}'
        else:
            return
        branch = Gst.parse_bin_from_description('queue ! ' + chain, True)
        if device:
            branch.get_by_name('output').props.device = device
        if codec != 'OPUS':
            video = branch.get_by_name('screen')
            if self.direct:
                window, rect = self.direct
                if not window.bind(video, rect):
                    self.hevc_failed = True
                    return
            self.video = video
        self.pipeline.add(branch)
        pad.link(branch.get_static_pad('sink'))
        branch.sync_state_with_parent()

    async def negotiate(self, action, argument):
        promise = Gst.Promise.new()
        self.rtc.emit(action, argument, promise)
        try:
            await asyncio.to_thread(promise.wait)
        except asyncio.CancelledError:
            promise.interrupt()
            raise
        reply = promise.get_reply()
        if reply and reply.has_field('error'):
            raise ValueError(reply.get_value('error'))
        if action.startswith('create-'):
            return reply.get_value(action.removeprefix('create-')).copy()

    async def answer(self, text, conference, allow_hevc=False):
        result, offer = GstSdp.SDPMessage.new_from_text(text)
        if result != GstSdp.SDPResult.OK or not offer or not offer.medias_len():
            raise ValueError('Invalid offer')
        first = offer.get_media(0)
        attributes = (first.get_attribute(i) for i in range(first.attributes_len()))
        self.hevc = any(a.key == 'rtpmap' and (a.value or '').lower().endswith(' h265/90000') for a in attributes)
        if self.hevc and not allow_hevc:
            raise ValueError('HEVC unavailable')
        layout = [('video', 'sendonly', 'h265/90000' if self.hevc else 'h264/90000')]
        if conference:
            if self.hevc:
                layout.append(('video', 'recvonly', 'h264/90000'))
            else:
                layout[0] = ('video', 'sendrecv', 'h264/90000')
            layout.append(('audio', 'sendrecv', 'opus/48000/2'))
        if offer.medias_len() != len(layout):
            raise ValueError('Invalid media count')
        self.sharing = True
        for index, (kind, expected, encoding) in enumerate(layout):
            media = offer.get_media(index)
            if media.get_media() != kind:
                raise ValueError('Unexpected media')
            attrs = [media.get_attribute(i) for i in range(media.attributes_len())]
            directions = {a.key for a in attrs} & {'sendonly', 'recvonly', 'sendrecv', 'inactive'}
            if kind == 'video' and expected == 'sendrecv' and directions == {'recvonly'}:
                self.sharing = False
            elif directions != {expected}:
                raise ValueError('Unexpected direction')
            pt = next((int(a.value.split()[0]) for a in attrs if a.key == 'rtpmap'
                       and (a.value or '').lower().endswith(' ' + encoding)), None)
            if pt is None or not 0 <= pt <= 127:
                raise ValueError('Unsupported codec')
            if self.hevc and index == 0:
                caps = Gst.Caps.from_string(f'application/x-rtp,media=video,encoding-name=H265,clock-rate=90000,payload={pt}')
                self.rtc.emit('add-transceiver', GstWebRTC.WebRTCRTPTransceiverDirection.RECVONLY, caps)
            elif conference:
                self.send(kind, index, pt)
        if self.pipeline.set_state(Gst.State.READY) == Gst.StateChangeReturn.FAILURE:
            raise RuntimeError('Could not open room devices')
        remote = GstWebRTC.WebRTCSessionDescription.new(GstWebRTC.WebRTCSDPType.OFFER, offer)
        await self.negotiate('set-remote-description', remote)
        answer = await self.negotiate('create-answer', None)
        negotiated = answer.sdp
        for index in range(offer.medias_len()):
            media = negotiated.get_media(index)
            if not media or not media.get_port() or any(
                    media.get_attribute(i).key == 'inactive' for i in range(media.attributes_len())):
                raise ValueError('Media negotiation failed')
        await self.negotiate('set-local-description', answer)
        if self.pipeline.set_state(Gst.State.PLAYING) == Gst.StateChangeReturn.FAILURE:
            raise RuntimeError('Could not start room devices')
        while self.rtc.props.ice_gathering_state != GstWebRTC.WebRTCICEGatheringState.COMPLETE:
            await asyncio.sleep(.01)
        local = self.rtc.props.local_description
        return local.sdp.as_text()

    async def watch(self, display, release):
        deadline = time.monotonic() + 8
        rendered = 0
        bus = self.pipeline.get_bus()
        try:
            while not self.hevc_failed:
                msg = bus.pop_filtered(Gst.MessageType.ERROR | Gst.MessageType.EOS)
                if msg:
                    if msg.type == Gst.MessageType.ERROR:
                        logging.error('Room media stopped: %s', msg.parse_error(), extra={'failure': 'media'})
                        if self.hevc and self.video and msg.src.has_as_ancestor(self.video.get_parent()):
                            self.hevc_failed = True
                    break
                if self.rtc.props.connection_state.value_nick in ('closed', 'failed'):
                    break
                if self.video and self.direct:
                    count = self.video.props.stats['rendered']
                    if count > rendered:
                        if not rendered:
                            display.direct_video()
                        rendered = count
                        deadline = time.monotonic() + 8
                elif self.video and (sample := self.video.emit('try-pull-sample', 0)):
                    info = GstVideo.VideoInfo.new_from_caps(sample.get_caps())
                    with sample.get_buffer().map(Gst.MapFlags.READ) as mapped:
                        image = np.ndarray((info.height, info.width, 3), dtype=np.uint8,
                                           buffer=mapped.data, strides=(info.stride[0], 3, 1))
                        display.video(np.ascontiguousarray(image))
                    deadline = time.monotonic() + 8
                if self.sharing and time.monotonic() >= deadline:
                    break
                await asyncio.sleep(.008)
        finally:
            await release(self)

    async def close(self):
        if self.monitor and self.monitor is not asyncio.current_task():
            self.monitor.cancel()
            await asyncio.gather(self.monitor, return_exceptions=True)
        self.rtc.disconnect(self.pad_handler)
        self.rtp.disconnect(self.buffer_handler)
        await asyncio.to_thread(self.pipeline.set_state, Gst.State.NULL)
        if self.direct and self.video:
            self.video.get_parent().remove(self.video)
            self.video = None
