"""Serve one local test document to the guest's own Wayland browser."""
import http.server
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time

count = int(sys.argv[1])
result = None


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path != '/':
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header('Content-Type', 'text/html; charset=utf-8')
        self.end_headers()
        self.wfile.write(page.encode())

    def do_POST(self):
        global result
        length = int(self.headers.get('Content-Length', 0))
        if self.path != '/done' or not 0 < length < 512000:
            self.send_error(400)
            return
        result = json.loads(self.rfile.read(length))
        self.send_response(204)
        self.end_headers()


with http.server.HTTPServer(('127.0.0.1', 0), Handler) as server:
    server.timeout = .5
    url = f'http://127.0.0.1:{server.server_port}/#{count}'
    firefox = shutil.which('firefox') or shutil.which('firefox-esr')
    base = Path.home()
    if firefox and Path('/snap/firefox').exists():
        base /= 'snap/firefox/common'
        base.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=base, prefix='scroll-') as profile:
        if firefox:
            cmd = [firefox, '--no-remote', '--profile', profile, '--kiosk', url]
        else:
            cmd = ['chromium', '--no-first-run', '--no-default-browser-check',
                   '--user-data-dir=' + profile, '--ozone-platform=wayland', '--kiosk', url]
        with subprocess.Popen(cmd, stdout=sys.stderr) as child:
            try:
                until = time.monotonic() + 22 + count / 40
                while result is None and child.poll() is None and time.monotonic() < until:
                    server.handle_request()
                if not result or len(result['times']) != count or result['y'] != (count - 1) * 8:
                    raise RuntimeError(f'Incomplete browser scroll ({child.poll()})')
                print(json.dumps(result))
            finally:
                child.terminate()
                try:
                    child.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    child.kill()
