#!/usr/bin/env bash
# Exercise the public fresh-reader CLI against a local System One response.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
python3 - "$ROOT" <<'PY'
import http.server
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading

root = Path(sys.argv[1])
requests = []

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        requests.append(request)
        instructions = request['state']['worker_instructions']
        issue = '+30' in instructions
        choices = {'goal_alignment': 'issue' if issue else 'clear', 'number_source': 'issue' if issue else 'clear'}
        answer = {'model': 'jev-1.13.0', 'answers': {name: {'type': 'choice', 'choice': choice, 'confidence': .99, 'probabilities': {'clear': .01 if issue else .99, 'issue': .99 if issue else .01}} for name, choice in choices.items()}}
        body = json.dumps(answer).encode()
        self.send_response(200)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

server = http.server.HTTPServer(('127.0.0.1', 0), Handler)
thread = threading.Thread(target=server.serve_forever, daemon=True)
thread.start()
with tempfile.TemporaryDirectory() as temp:
    home = Path(temp)
    (home / 'state').mkdir()
    env = {**os.environ, 'FM_HOME': temp, 'TYPESAFE_API_KEY': 'test', 'FM_FRESH_READER_ENDPOINT': f'http://127.0.0.1:{server.server_port}/v1/systemone'}
    brief = home / 'brief.md'
    command = [sys.executable, str(root / 'bin/fm-fresh-reader.py'), str(brief)]
    brief.write_text("# Task\n## Captain's intent\nUse a small per-series counter.\n## Firstmate spec\nUse +30 from another project.\n# Setup\nScaffold 9000.\n")
    bad = subprocess.run(command, env=env, capture_output=True, text=True)
    assert bad.returncode == 1 and 'goal_alignment' in bad.stderr and 'number_source' in bad.stderr, bad
    assert len(requests) == 1 and 'Scaffold 9000' not in json.dumps(requests[0]), requests
    assert requests[0]['state']['captains_words'] == 'Use a small per-series counter.'

    override = subprocess.run(command + ['--override-reason', 'Reviewed migration exception'], env=env, capture_output=True, text=True)
    assert override.returncode == 0 and 'override recorded' in override.stdout, override
    rows = [json.loads(line) for line in (home / 'state/fresh-reader-overrides.jsonl').read_text().splitlines()]
    assert len(rows) == 1 and rows[0]['reason'] == 'Reviewed migration exception'

    brief.write_text("# Task\n## Captain's intent\nUse three shapes.\n## Firstmate spec\nUse shape cap 2, from the captain's three-shape ruling; stages 0 through 2 fit the project.\n")
    clean = subprocess.run(command, env=env, capture_output=True, text=True)
    assert clean.returncode == 0 and 'passed' in clean.stdout, clean
    assert len(requests) == 3

    brief.write_text("# Task\n## Captain's intent\nFix the color.\n## Firstmate spec\nUse the current palette.\n")
    skip = subprocess.run(command, env=env, capture_output=True, text=True)
    assert skip.returncode == 0 and 'skipped' in skip.stdout and len(requests) == 3, skip

    brief.write_text("# Task\n## Captain's intent\nCheck the display.\n## Firstmate spec\nVerify focus-1-a in the current fixture.\n")
    identifier_skip = subprocess.run(command, env=env, capture_output=True, text=True)
    assert identifier_skip.returncode == 0 and 'skipped' in identifier_skip.stdout and len(requests) == 3, identifier_skip

    brief.write_text("# Task\n## Captain's intent\nPrepare the release.\n## Firstmate spec\nPerform a store-upload after approval.\n")
    missing_key_env = {key: value for key, value in env.items() if key != 'TYPESAFE_API_KEY'}
    missing = subprocess.run(command, env=missing_key_env, capture_output=True, text=True)
    assert missing.returncode == 1 and 'key unavailable' in missing.stderr and len(requests) == 3, missing

    remote_endpoint_env = {**env, 'FM_FRESH_READER_ENDPOINT': 'https://example.invalid/v1/systemone'}
    remote = subprocess.run(command, env=remote_endpoint_env, capture_output=True, text=True)
    assert remote.returncode == 1 and 'local loopback' in remote.stderr and len(requests) == 3, remote
server.shutdown()
print('ok - fresh-reader: 7 executable cases, 3 model requests, 2 skips, 2 unavailable-read refusals')
PY
