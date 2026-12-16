#!/usr/bin/env python3
"""Loopback-only integration fixture. No real credentials or hub required."""
import json
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

TOKEN = '11111111-1111-4111-8111-111111111111'
REQUEST = '22222222-2222-4222-8222-222222222222'
RESPONSE = '33333333-3333-4333-8333-333333333333'
CLIENT = '44444444-4444-4444-8444-444444444444'
records = []
lock = threading.Lock()


class Handler(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def log_message(self, *_):
        pass

    def send(self, code, body, content_type='application/json'):
        data = json.dumps(body).encode()
        self.send_response(code)
        self.send_header('Content-Type', content_type)
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def handle_request(self):
        body = json.loads(self.rfile.read(int(self.headers.get('Content-Length', 0))) or 'null')
        auth = self.headers.get('Authorization')
        with lock:
            records.append(dict(method=self.command, path=self.path, body=body, auth=auth))
        if self.path == '/stats':
            with lock:
                snapshot = list(records)
            return self.send(200, snapshot)
        if self.path == '/clients/register':
            assert body == {'name': 'fixture', 'capabilities': 7} and auth is None
            return self.send(201, {'credential': TOKEN})
        if auth == 'Bearer unauthorized':
            return self.send(401, {'error': 'secret must never appear in UI'})
        if self.path == '/clients/availability' and auth == 'Bearer slow-drip':
            data = b'{"available":true}'
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.send_header('Content-Length', str(len(data)))
            self.end_headers()
            try:
                for byte in data:
                    self.wfile.write(bytes([byte]))
                    self.wfile.flush()
                    time.sleep(.1)  # Always active, but total response exceeds the deadline.
            except (BrokenPipeError, ConnectionResetError):
                pass
            return
        if self.path == '/clients/availability':
            assert isinstance(body['available'], bool)
            return self.send(200, dict(id=CLIENT, name='fixture', capabilities=7, available=body['available']))
        if self.path == '/clients/events':
            if auth == 'Bearer redirect':
                self.send_response(302)
                self.send_header('Location', '/redirect-target')
                self.send_header('Content-Length', '0')
                self.end_headers()
                return
            self.send_response(200)
            self.send_header('Content-Type', 'text/event-stream; charset=utf-8')
            self.send_header('Connection', 'close')
            self.end_headers()
            self.close_connection = True
            if auth == 'Bearer malformed':
                frames = b'event: connected\ndata: {"client_id":false}\n\n'
            elif auth == 'Bearer idle':
                frames = ('event: connected\ndata: {"client_id":"' + CLIENT + '"}\n\n').encode()
            else:
                frames = (f'event: connected\r\ndata: {{"client_id":"{CLIENT}"}}\r\n\r\n'
                          'event: sessions_snapshot\ndata: {"revision":18446744073709551615,\ndata: "hosts":[]}\n\n'
                          f'event: interaction_request\ndata: {{"request":{{"id":"{REQUEST}","session_id":"{CLIENT}","prompt":"Café?","actions":[{{"id":"reply","kind":"reply_text","params":{{}}}}]}},"notify":true}}\n\n'
                          f'event: response_status\ndata: {{"request_id":"{REQUEST}","response_id":"{RESPONSE}","status":"delivered"}}\n\n').encode()
            try:
                # Deliberately split fields, JSON, CRLF and UTF-8 sequences.
                for i in range(0, len(frames), 3):
                    self.wfile.write(frames[i:i+3])
                    self.wfile.flush()
                    time.sleep(.001)
                if auth == 'Bearer idle':
                    time.sleep(3)
            except (BrokenPipeError, ConnectionResetError):
                pass
            return
        if self.path == f'/requests/{REQUEST}/responses':
            assert body == {'action_id': 'reply', 'payload': {'text': ' keep whitespace '}}
            code = {'Bearer failed': 503, 'Bearer conflict': 409, 'Bearer missing': 404,
                    'Bearer forbidden': 403, 'Bearer validation': 400, 'Bearer authdb': 503,
                    'Bearer uncertain': 503}.get(auth, 202)
            if auth == 'Bearer failed':
                return self.send(code, dict(error='agent delivery unavailable', request_id=REQUEST, response_id=RESPONSE, status='failed'))
            if code != 202:
                return self.send(code, {'error': 'client authentication unavailable' if auth == 'Bearer authdb' else 'private details'})
            return self.send(202, dict(request_id=REQUEST, response_id=RESPONSE, status='accepted'))
        self.send(404, {'error': 'fixture route missing'})

    do_GET = do_POST = do_PATCH = handle_request


server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
with open(sys.argv[1], 'w') as f:
    f.write(str(server.server_port))
server.serve_forever()
