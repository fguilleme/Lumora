"""Loopback-only test double. No model or external requests. Returns a fixed PNG fixture."""
import argparse
import base64
import email.parser
import email.policy
import http.server
import json
import struct
from pathlib import Path

parser = argparse.ArgumentParser()
parser.add_argument('fixture')
args = parser.parse_args()
fixture = Path(args.fixture).read_bytes()
assert fixture.startswith(b'\x89PNG')

def jpeg_info(data):
    assert data[:2] == b'\xff\xd8'
    offset, size, exif = 2, None, False
    while offset + 4 < len(data):
        assert data[offset] == 255
        marker = data[offset + 1]
        if marker in (0xDA, 0xD9):
            break
        length = int.from_bytes(data[offset + 2:offset + 4], 'big')
        segment = data[offset + 4:offset + 2 + length]
        if marker in (0xC0, 0xC1, 0xC2):
            height, width = struct.unpack('>HH', segment[1:5])
            size = [width, height]
        if marker == 0xE1 and segment.startswith(b'Exif'):
            exif = True
        offset += 2 + length
    return size, exif

class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        raw = self.rfile.read(int(self.headers['Content-Length']))
        message = email.parser.BytesParser(policy=email.policy.default).parsebytes(
            ('Content-Type: ' + self.headers['Content-Type'] + '\r\nMIME-Version: 1.0\r\n\r\n').encode() + raw)
        fields = {part.get_param('name', header='content-disposition'): part.get_payload(decode=True) for part in message.iter_parts()}
        size, exif = jpeg_info(fields['image'])
        Path('/tmp/lumora-ai-mock-received.json').write_text(json.dumps({
            'prompt': fields['prompt'].decode(), 'size': size,
            'has_exif': exif, 'has_authorization': bool(self.headers.get('Authorization'))
        }))
        output = base64.b64encode(fixture).decode()
        body = json.dumps({'data': [{'b64_json': output}]}).encode()
        self.send_response(200)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *_):
        pass

http.server.ThreadingHTTPServer(('127.0.0.1', 8765), Handler).serve_forever()
