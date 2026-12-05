#!/usr/bin/env python3
"""Loopback integration: multiple slow mirrors share one operation budget."""
from pathlib import Path
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
import subprocess
import threading
import tempfile
import time
import os

root = Path(__file__).resolve().parents[1]
requests = []
class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        requests.append(self.path)
        time.sleep(8)
        try:
            self.send_response(200)
            self.end_headers()
            self.wfile.write(b'unreachable')
        except (BrokenPipeError, ConnectionResetError):
            pass
    def log_message(self, *args):
        pass
server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
server.daemon_threads = True
threading.Thread(target=server.serve_forever, daemon=True).start()
env = dict(os.environ, XM_DOWNLOAD_TIMEOUT='2', IO=str(root/'lib/io.sh'))
with tempfile.TemporaryDirectory() as td:
    start = time.monotonic()
    proc = subprocess.run(['bash','-c',
        'source "$IO"; command_exists(){ command -v "$1" >/dev/null; }; download_file_multi "$1/out" "$2/one" "$2/two"',
        'deadline',td,f'http://127.0.0.1:{server.server_port}'], env=env, capture_output=True, timeout=6)
    elapsed = time.monotonic()-start
    assert proc.returncode != 0, proc.stdout
    assert elapsed < 3.6, elapsed
    assert requests == ['/one'], requests
server.shutdown()
print(f'PASS operation deadline across tools and mirrors ({elapsed:.2f}s, {len(requests)} request)')
