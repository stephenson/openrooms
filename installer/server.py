import os
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path


installer = Path('dist/install').read_bytes()


class Handler(BaseHTTPRequestHandler):
    def do_HEAD(self):
        if self.path != '/install':
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header('Content-Type', 'text/plain; charset=utf-8')
        self.send_header('Content-Length', str(len(installer)))
        self.send_header('X-Content-Type-Options', 'nosniff')
        self.send_header('Cache-Control', 'no-store')
        self.end_headers()
        if self.command == 'GET':
            self.wfile.write(installer)

    do_GET = do_HEAD


ThreadingHTTPServer(('0.0.0.0', int(os.environ['PORT'])), Handler).serve_forever()
