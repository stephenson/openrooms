from functools import lru_cache

import pygame as pg
import qrcode

INK = '#0b1034'
MUTED = '#becaf1'
GREEN = '#63faca'
AMBER = '#ffc57e'


@lru_cache
def font(size, weight):
    return pg.font.Font(f'/usr/share/fonts/opentype/inter/Inter-{weight}.otf', size)


class Display:
    def __init__(self, install_url, room_id):
        self.room_id = room_id
        qr = qrcode.QRCode()
        qr.add_data(install_url)
        self.modules = qr.get_matrix()
        pg.display.init()
        pg.font.init()
        pg.mouse.set_visible(False)
        self.tv = pg.display.set_mode((0, 0), pg.FULLSCREEN)
        self.canvas = pg.Surface((1920, 1080))
        glow = pg.Surface((480, 270))
        for radius in range(600, 0, -1):
            shade = pg.Color(INK).lerp('#1644ad', (1 - radius / 600) ** 2)
            pg.draw.circle(glow, shade, (390, 350), radius)
        self.background = pg.transform.smoothscale(glow, self.canvas.get_size())

    def label(self, text, x, y, size, color='white', weight='Medium', limit=1500):
        face = font(size, weight)
        if face.size(text)[0] > limit:
            face = font(max(12, int(size * limit / face.size(text)[0])), weight)
        image = face.render(text, True, color)
        self.canvas.blit(image, image.get_rect(center=(x, y)))

    def header(self, name, status, color, message):
        self.canvas.blit(self.background, (0, 0))
        self.label('OpenRooms', 243, 98, 40, weight='SemiBold')
        width = font(34, 'Medium').size(status)[0]
        pg.draw.circle(self.canvas, color, (1762 - width, 98), 10)
        self.label(status, 1792 - width // 2, 98, 34)
        self.label(name, 960, 360, 132, weight='SemiBold', limit=1664)
        self.label(message, 960, 492, 42, MUTED, 'Regular')

    def show(self):
        self.tv.fill('black')
        rect = self.canvas.get_rect().fit(self.tv.get_rect())
        self.tv.blit(pg.transform.smoothscale(self.canvas, rect.size), rect)
        pg.display.flip()

    def idle(self, name, code):
        self.header(name, 'Available', GREEN, 'Choose this room in OpenRooms on your Mac and enter the code.')
        for i, digit in enumerate(code):
            self.label(digit, 443 + i * 110 + (64 if i >= 3 else 0), 720, 164, '#84f6ff', 'SemiBold')
        self.label(f'Room ID: {self.room_id}', 750, 876, 36, MUTED, limit=770)
        pg.draw.line(self.canvas, '#455895', (1220, 610), (1220, 910), 2)
        self.label('Get the Mac app', 1465, 895, 32)
        pg.draw.rect(self.canvas, 'white', (1337, 598, 256, 256), border_radius=24)
        step = 252 // len(self.modules)
        offset = len(self.modules) * step // 2
        for y, row in enumerate(self.modules):
            for x, dark in enumerate(row):
                if dark:
                    pg.draw.rect(self.canvas, INK, (1465 - offset + x * step, 726 - offset + y * step, step, step))
        self.show()

    def testing(self, name, device):
        self.header(name, 'In use', AMBER, f'Testing the {device}…')
        self.show()

    def updating(self, name):
        self.header(name, 'Restarting', AMBER, 'Updating OpenRooms…')
        self.show()

    def offline(self, name):
        self.header(name, 'Offline', AMBER, 'Waiting for the office network…')
        self.show()

    def connecting(self, name):
        self.header(name, 'In use', GREEN, 'Setting up the room…')
        self.show()

    def connected(self, name, conference, sharing):
        self.conference = conference
        self.header(name, 'In use', GREEN, 'Waiting for your screen…' if sharing else
                    'Room devices connected. Your screen is private.')
        self.label('Camera and microphone active' if conference else 'Camera and microphone off',
                   960, 682, 42, AMBER if conference else MUTED)
        self.show()

    def video_area(self, conference):
        area = self.tv.get_rect()
        if conference:
            area.top = self.badge().get_height()
            area.height -= area.top
        return area

    def badge(self):
        size = max(14, self.tv.get_width() // 90)
        return font(size, 'Medium').render('  Camera and mic active  ', True, 'white', INK)

    def direct_video(self):
        self.tv.fill('black')
        self.show_video()

    def video(self, image):
        h, w, _ = image.shape
        frame = pg.image.frombuffer(image, (w, h), 'RGB')
        rect = frame.get_rect().fit(self.tv.get_rect())
        self.tv.fill('black')
        self.tv.blit(frame if rect.size == (w, h) else pg.transform.scale(frame, rect.size), rect)
        self.show_video()

    def show_video(self):
        if self.conference:
            badge = self.badge()
            self.tv.blit(badge, badge.get_rect(topright=(self.tv.get_width(), 0)))
        pg.display.flip()

    def poll(self):
        return all(event.type != pg.QUIT for event in pg.event.get())
