"""Connect FreeRDP 3.15 at a fixed geometry/scale and count client-visible frame changes.

Method: once the host creates /evidence/start, poll a 32px-wide central vertical strip
across the webpage viewport (excluding Chrome's top toolbar) via XGetImage + BLAKE2b
at ~120 Hz until /evidence/stop appears. Every distinct hash transition counts as one
decoded frame visually delivered to the client window.
"""
import hashlib
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

from Xlib import X, display

host, port, geom, scale, gfx_flag = sys.argv[1:6]
width, height = map(int, geom.split('x'))
out = Path('/evidence')
screen = display.Display()
root = screen.screen().root
client = None

args = [
    f'/v:{host}:{port}',
    '/u:' + os.environ.get('RDP_USER', 'browser'),
    '/p:' + Path('/pw').read_text().strip(),
    '/cert:ignore',
    f'/size:{width}x{height}',
    f'/scale-desktop:{scale}',
    '/scale-device:100',
    '/bpp:32',
    '-decorations',
    '/network:lan',
    gfx_flag,
    '/log-level:INFO',
]

try:
    with (out / 'freerdp.log').open('w') as log:
        client = subprocess.Popen(
            ['xfreerdp3', '/args-from:stdin'],
            stdin=subprocess.PIPE,
            stdout=log,
            stderr=subprocess.STDOUT,
            text=True,
            start_new_session=True,
        )
        client.stdin.write('\n'.join(args) + '\n')
        client.stdin.close()

        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            assert client.poll() is None, 'FreeRDP exited before window mapped'
            windows = [
                w for w in root.query_tree().children
                if 'freerdp' in str(w.get_wm_class()).lower()
                and w.get_attributes().map_state == X.IsViewable
            ]
            if len(windows) == 1:
                g = windows[0].get_geometry()
                if (g.width, g.height) == (width, height):
                    break
            time.sleep(0.1)
        else:
            raise AssertionError(f'FreeRDP window did not map at {width}x{height}')

        (out / 'ready').write_text('ok\n')

        # Wait for the host benchmark window to start.
        start_flag = out / 'start'
        stop_flag = out / 'stop'
        wait_deadline = time.monotonic() + 90
        while not start_flag.exists():
            assert client.poll() is None, 'FreeRDP exited while waiting for start signal'
            if time.monotonic() > wait_deadline:
                raise AssertionError('Timed out waiting for start signal')
            time.sleep(0.05)

        # Sample a 32px-wide vertical strip through the page content (~120 Hz target).
        strip_w = 32
        strip_x = max(0, (width // 2) - (strip_w // 2))
        strip_y = min(height - 64, round(130 * int(scale) / 100))
        strip_h = max(64, min(height - strip_y - 16, 600))

        t0 = time.monotonic()
        last_hash = None
        change_stamps = []
        polls = 0
        while not stop_flag.exists():
            if client.poll() is not None:
                break
            raw = root.get_image(strip_x, strip_y, strip_w, strip_h, X.ZPixmap, 0xffffffff).data
            digest = hashlib.blake2b(raw, digest_size=8).digest()
            now = time.monotonic()
            polls += 1
            if last_hash is not None and digest != last_hash:
                change_stamps.append(now)
            last_hash = digest
            # Pace to ~125 Hz (8 ms period) to stay far above 60 Hz while keeping client CPU low.
            next_t = t0 + polls * 0.008
            rem = next_t - time.monotonic()
            if rem > 0.0005:
                time.sleep(rem)

        elapsed = max(0.001, time.monotonic() - t0)
        deltas_ms = sorted((change_stamps[i] - change_stamps[i - 1]) * 1000.0 for i in range(1, len(change_stamps)))
        p50 = round(deltas_ms[len(deltas_ms) // 2], 2) if deltas_ms else 0.0
        p95 = round(deltas_ms[min(len(deltas_ms) - 1, int(len(deltas_ms) * 0.95))], 2) if deltas_ms else 0.0
        result = {
            'method': 'xvfb_central_strip_xgetimage_blake2b_125hz',
            'strip_box': [strip_x, strip_y, strip_w, strip_h],
            'elapsed_seconds': round(elapsed, 3),
            'polls': polls,
            'poll_hz': round(polls / elapsed, 1),
            'changed_frames': len(change_stamps),
            'client_received_fps': round(len(change_stamps) / elapsed, 2),
            'change_p50_ms': p50,
            'change_p95_ms': p95,
        }
        (out / 'client-fps.json').write_text(json.dumps(result, indent=2) + '\n')
        print(json.dumps(result), flush=True)
finally:
    if client and client.poll() is None:
        os.killpg(client.pid, signal.SIGTERM)
        try:
            client.wait(timeout=5)
        except subprocess.TimeoutExpired:
            os.killpg(client.pid, signal.SIGKILL)
            client.wait()
    screen.close()
