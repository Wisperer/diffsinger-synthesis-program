#!/usr/bin/env python3
"""Synthesis test: POST /v1/synth/audio while sampling GPU memory."""
import json, subprocess, threading, time, urllib.request, base64, sys

BASE = 'http://127.0.0.1:%s/v1' % (sys.argv[1] if len(sys.argv) > 1 else '13711')
SINGER = 'nem-multisynth-fi=1.0:singer/nem-multisynth-fi'

def gpu_mem():
    out = subprocess.run(['nvidia-smi', '--query-gpu=index,memory.used', '--format=csv,noheader,nounits'],
                         capture_output=True, text=True).stdout.strip()
    return out.replace('\n', ' | ')

samples = []
stop = False
def sampler():
    while not stop:
        samples.append((time.time(), gpu_mem()))
        time.sleep(0.15)

body = {
    "context": {"arch": "diffsinger", "archExtra": {},
                "singers": [{"id": SINGER, "extra": {}}]},
    "input": {
        "pieceDuration": 1.5,
        "notes": [{
            "position": {"gap": 0, "duration": 1.5},
            "cent": 6000,
            "pronunciation": "k u q k a",
            "language": "fin",
            "phonemes": [
                {"token": "k", "onset": True, "language": "fin", "start": 0.0},
                {"token": "u", "onset": False, "language": "fin", "start": 0.3},
                {"token": "q", "onset": True, "language": "fin", "start": 0.6},
                {"token": "k", "onset": True, "language": "fin", "start": 0.9},
                {"token": "a", "onset": False, "language": "fin", "start": 1.2}],
            "kind": "normal"}],
        "mix": [],
        "mixSampleRate": 44100,
        "parameters": {
            "pitch": {"values": [0.47], "sampleRate": 1},
            "breathiness": {"values": [0.5], "sampleRate": 1},
            "voicing": {"values": [1.0], "sampleRate": 1},
            "tension": {"values": [0.5], "sampleRate": 1},
            "gender": {"values": [0.5], "sampleRate": 1},
            "velocity": {"values": [0.5], "sampleRate": 1},
            "tone_shift": {"values": [0.5], "sampleRate": 1}
        }
    }
}

th = threading.Thread(target=sampler, daemon=True)
th.start()
t0 = time.time()
req = urllib.request.Request(BASE + '/synth/audio', data=json.dumps(body).encode(),
                             headers={'Content-Type': 'application/json'})
try:
    with urllib.request.urlopen(req, timeout=300) as r:
        resp = json.loads(r.read())
    status = 'OK'
except urllib.error.HTTPError as e:
    status = f'HTTP {e.code}'
    print(e.read().decode()[:800])
except Exception as e:
    status = f'ERR {e}'
dt = time.time() - t0
stop = True
th.join(timeout=1)

print(f'status={status} elapsed={dt:.2f}s')
print('GPU samples during request:')
seen = set()
for t, s in samples:
    if s not in seen:
        seen.add(s)
        print(f'  +{t-samples[0][0]:.1f}s  {s}')
if status == 'OK':
    out = resp.get('output', resp)
    url = out.get('audioUrl') if isinstance(out, dict) else None
    print('response keys:', list(resp.keys()))
    if url and url.startswith('data:'):
        b64 = url.split(',', 1)[1]
        raw = base64.b64decode(b64)
        open('/home/fletcher/.hermes/cache/scratch/cuda-test.wav', 'wb').write(raw)
        print(f'WAV saved: {len(raw)} bytes')
    else:
        print(json.dumps(resp)[:400])