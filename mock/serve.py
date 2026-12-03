#!/usr/bin/env python3
"""
Fake game server, so the tablet UI can be looked at without launching BeamNG.

Serves ui/console.html plus /api/poll and /api/press with made-up vehicle data.
The UI in the browser is the real one - only the numbers are fake.

    python mock/serve.py [port]
    -> http://127.0.0.1:8765/
"""
import json
import os
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
UI = os.path.join(ROOT, 'ui', 'console.html')

SCENARIOS = {
    # a normal road car, driving
    'car': {
        'car': 'etk800',
        'avail': ['esc'],
        'extra': [],
        'st': {
            'ls': 1, 'hb': 0, 'lb': 1, 'fog': 1, 'lbar': 0,
            'sl': 1, 'sr': 0, 'hz': 0, 'ign': 2, 'eng': 1, 'pb': 0,
            'rpm': 3180, 'spd': 24.2, 'fuel': 0.62, 'wt': 89, 'ot': 95,
            'gear': 4, 'chk': 0, 'escv': 0, 'tcsv': 1, 'absv': 0,
            'hasabs': 1, 'hasesc': 1,
        },
    },
    # an emergency vehicle: the console grows the features the car actually has
    'police': {
        'car': 'bastion_police',
        'avail': ['esc', 'lightbar', 'diffs', 'fourwd', 'range', 'nos', 'twostep', 'linelock', 'transbrake', 'cruise'],
        'extra': [
            {'id': 'bastion_police__siren', 'title': 'Сирена'},
            {'id': 'bastion_police__siren_wail', 'title': 'Вой'},
            {'id': 'bastion_police__siren_yelp', 'title': 'Короткий'},
        ],
        'st': {
            'ls': 2, 'hb': 1, 'lb': 1, 'fog': 0, 'lbar': 2,
            'sl': 0, 'sr': 1, 'hz': 1, 'ign': 2, 'eng': 1, 'pb': 1,
            'rpm': 1420, 'spd': 0.4, 'fuel': 0.18, 'wt': 102, 'ot': 110,
            'gear': 0, 'chk': 1, 'escv': 1, 'tcsv': 0, 'absv': 0,
            'hasabs': 1, 'hasesc': 1,
        },
    },
    # nothing spawned
    'empty': {'car': '', 'avail': [], 'extra': [], 'st': {}, 'live': False},
}

SCENARIO = 'car'
PRESSED = []


class Handler(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.0'

    def log_message(self, *a):
        pass

    def _send(self, code, ctype, body):
        b = body.encode('utf-8')
        self.send_response(code)
        self.send_header('Content-Type', ctype)
        self.send_header('Content-Length', str(len(b)))
        self.send_header('Cache-Control', 'no-store')
        self.end_headers()
        self.wfile.write(b)

    def do_GET(self):
        global SCENARIO
        u = urlparse(self.path)

        if u.path in ('/', '/index.html'):
            with open(UI, 'r', encoding='utf-8') as f:
                return self._send(200, 'text/html; charset=utf-8', f.read())

        if u.path == '/api/poll':
            q = parse_qs(u.query)
            if 'scenario' in q:
                SCENARIO = q['scenario'][0]
            sc = SCENARIOS.get(SCENARIO, SCENARIOS['car'])
            payload = dict(sc)
            payload.setdefault('live', True)
            payload['ok'] = True
            return self._send(200, 'application/json; charset=utf-8', json.dumps(payload))

        if u.path == '/api/press':
            q = parse_qs(u.query)
            act = (q.get('act') or [''])[0]
            val = (q.get('v') or ['1'])[0]
            PRESSED.append('%s=%s' % (act, val))
            print('  press: %-28s v=%s   (total %d)' % (act, val, len(PRESSED)))
            return self._send(200, 'application/json; charset=utf-8', json.dumps({'ok': True}))

        if u.path == '/api/ping':
            return self._send(200, 'application/json; charset=utf-8', '{"ok":true}')

        return self._send(404, 'text/plain; charset=utf-8', 'nope')


def main():
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8765
    srv = ThreadingHTTPServer(('127.0.0.1', port), Handler)
    print('mock game server on http://127.0.0.1:%d/' % port)
    print('scenarios: ' + ', '.join(SCENARIOS))
    print('switch with http://127.0.0.1:%d/api/poll?scenario=police  (the page picks it up)' % port)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == '__main__':
    main()
