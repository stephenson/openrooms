from functools import lru_cache

import pygame as pg
import qrcode

INK = '#171b1d'
MUTED = '#535f63'
RULE = '#e3e7e8'
GREEN = '#00a676'
AMBER = '#c75300'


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
        self.background = self.canvas.copy()
        self.background.fill('white')
        for x in (96, 1824):
            pg.draw.line(self.background, RULE, (x, 0), (x, 1080), 2)
        pg.draw.line(self.background, RULE, (0, 174), (1920, 174), 2)
        for y in range(657, 1080, 36):
            for x in range(132, 1824, 36):
                pg.draw.circle(self.background, RULE, (x, y), 2)

        ring = pg.Surface((360, 360), pg.SRCALPHA)
        pg.draw.circle(ring, 'white', (180, 180), 180, 52)
        for y in range(360):
            color = pg.Color('#2fc351').lerp('#26a647', y / 359)
            ring.fill(color, (0, y, 360, 1), pg.BLEND_RGBA_MULT)
        self.background.blit(pg.transform.smoothscale(ring, (48, 48)), (176, 68))

    def label(self, text, x, y, size, color=INK, weight='Medium', limit=1500):
        face = font(size, weight)
        if face.size(text)[0] > limit:
            face = font(max(12, int(size * limit / face.size(text)[0])), weight)
        image = face.render(text, True, color)
        self.canvas.blit(image, image.get_rect(center=(x, y)))

    def header(self, name, status, color, message):
        self.canvas.blit(self.background, (0, 0))
        self.label('Phone.inc', 348, 92, 44, weight='SemiBold')
        width = font(34, 'Medium').size(status)[0]
        pg.draw.circle(self.canvas, color, (1714 - width, 92), 10)
        self.label(status, 1744 - width // 2, 92, 34)
        self.label(name, 960, 399, 138)
        self.label(message, 960, 550, 44, MUTED, 'Regular')

    def show(self):
        self.tv.fill('black')
        rect = self.canvas.get_rect().fit(self.tv.get_rect())
        self.tv.blit(pg.transform.smoothscale(self.canvas, rect.size), rect)
        pg.display.flip()

    def idle(self, name, code):
        self.header(name, 'Available', GREEN, 'Select this room in the Rooms app on your Mac.')
        card = pg.Rect(314, 644, 1292, 320)
        for spread in range(24, 0, -1):
            shade = pg.Color('#e7eaeb').lerp('white', spread / 24)
            pg.draw.rect(self.canvas, shade, card.move(0, 8).inflate(spread * 2, spread * 2),
                         border_radius=48 + spread)
        pg.draw.rect(self.canvas, 'white', card, border_radius=48)
        pg.draw.rect(self.canvas, RULE, card, 2, border_radius=48)
        self.label('Enter this code', 710, 704, 36, MUTED)
        for i, digit in enumerate(code):
            self.label(digit, 467 + i * 86 + (56 if i >= 3 else 0), 802, 122)
        self.label(f'Room ID: {self.room_id}', 710, 904, 32, MUTED, limit=720)
        pg.draw.line(self.canvas, RULE, (1106, 692), (1106, 916), 2)
        self.label('Get the Mac app', 1356, 700, 32, MUTED)
        step = 225 // len(self.modules)
        offset = len(self.modules) * step // 2
        for y, row in enumerate(self.modules):
            for x, dark in enumerate(row):
                if dark:
                    pg.draw.rect(self.canvas, INK, (1356 - offset + x * step, 834 - offset + y * step, step, step))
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
        self.canvas.fill('white', (612, 744, 696, 100))
        self.label('Camera and microphone active' if conference else 'Camera and microphone off',
                   960, 794, 38, AMBER if conference else MUTED)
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
