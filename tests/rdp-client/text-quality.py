"""Capture a settled 1280x720@100% RDP frame for a given codec and measure RDP bytes."""
import json
import os
from pathlib import Path
import signal
import socket
import struct
import subprocess
import sys
import time

from PIL import Image, ImageChops
from Xlib import X, display
from Xlib.ext import xtest

host, port, label, profile = sys.argv[1:5]
assert profile in ('avc420', 'rfx', 'rfx_wan'), f'unsupported profile: {profile}'
out = Path('/evidence')
screen = display.Display()
root = screen.screen().root
client = None

WIDTH, HEIGHT = 1280, 720


def rdp_network_bytes():
    # Linux INET_DIAG_INFO / TCP_INFO counts only this disposable RDP socket.
    netlink = socket.socket(socket.AF_NETLINK, socket.SOCK_DGRAM, 4)
    netlink.settimeout(3)
    try:
        request = struct.pack('=BBBBI', socket.AF_INET, 6, 2, 0, 0xffffffff) + bytes(48)
        netlink.sendto(struct.pack('=IHHII', 16 + len(request), 20, 0x301, 1, 0) + request, (0, 0))
        matches = []
        while True:
            packet = netlink.recv(65536)
            offset = 0
            while offset < len(packet):
                length, kind, _, _, _ = struct.unpack_from('=IHHII', packet, offset)
                assert length >= 16
                message = packet[offset + 16:offset + length]
                offset += (length + 3) & ~3
                if kind == 3:
                    assert len(matches) == 1, f'Expected one disposable RDP TCP socket: {len(matches)}'
                    return matches[0]
                if kind != 20 or struct.unpack_from('!H', message, 6)[0] != int(port):
                    continue
                position = 72
                while position + 4 <= len(message):
                    size, attribute = struct.unpack_from('=HH', message, position)
                    assert size >= 4
                    value = message[position + 4:position + size]
                    position += (size + 3) & ~3
                    if attribute == 2:
                        matches.append(dict(
                            received=struct.unpack_from('=Q', value, 128)[0],
                            sent=struct.unpack_from('=Q', value, 200)[0],
                        ))
    finally:
        netlink.close()


def capture():
    windows = [w for w in root.query_tree().children if 'freerdp' in str(w.get_wm_class()).lower()]
    g = windows[0].get_geometry() if windows else root.get_geometry()
    raw = root.get_image(0, 0, g.width, g.height, X.ZPixmap, 0xffffffff)
    return Image.frombytes('RGB', (g.width, g.height), raw.data, 'raw', 'BGRX').crop((0, 0, WIDTH, HEIGHT))


args = [
    f'/v:{host}:{port}',
    '/u:' + os.environ.get('RDP_USER', 'browser'),
    '/p:' + Path('/pw').read_text().strip(),
    '/cert:ignore',
    f'/size:{WIDTH}x{HEIGHT}',
    '/scale-desktop:100',
    '/scale-device:100',
    '/bpp:32',
    '-decorations',
    '/log-level:INFO',
]
if profile == 'avc420':
    args += ['/network:lan', '/gfx:AVC420']
elif profile == 'rfx':
    args += ['/network:lan', '/gfx:RFX']
else:
    args += ['/network:wan', '/gfx:RFX']

try:
    with (out / f'{label}-freerdp.log').open('w') as log:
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

        # Wait for the viewer window to map at 1280x720.
        deadline = time.monotonic() + 25
        while time.monotonic() < deadline:
            assert client.poll() is None, f'{label}: RDP client exited before mapping'
            windows = [
                w for w in root.query_tree().children
                if 'freerdp' in str(w.get_wm_class()).lower()
                and w.get_attributes().map_state == X.IsViewable
            ]
            if len(windows) == 1:
                g = windows[0].get_geometry()
                if (g.width, g.height) == (WIDTH, HEIGHT):
                    break
            time.sleep(0.1)
        else:
            raise AssertionError(f'{label}: viewer window did not map at {WIDTH}x{HEIGHT}')

        # Park the cursor at the bottom-right corner outside text regions.
        xtest.fake_input(screen, X.MotionNotify, x=WIDTH - 1, y=HEIGHT - 1)
        screen.sync()

        # Wait until the split light/dark static page is rendered.
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            assert client.poll() is None, f'{label}: RDP client exited while waiting for page'
            frame = capture()
            left_px = frame.getpixel((12, 160))
            right_px = frame.getpixel((WIDTH - 12, 160))
            if all(c > 230 for c in left_px) and all(c < 50 for c in right_px):
                break
            time.sleep(0.25)
        else:
            capture().save(out / f'{label}-timeout.png')
            raise AssertionError(f'{label}: static text target did not render (left={left_px}, right={right_px})')

        # Wait until two consecutive screenshots 1.5s apart are identical.
        deadline = time.monotonic() + 30
        prev = capture()
        settled = None
        while time.monotonic() < deadline:
            time.sleep(1.5)
            assert client.poll() is None, f'{label}: RDP client exited during settle'
            curr = capture()
            if ImageChops.difference(prev, curr).getbbox() is None:
                settled = curr
                break
            prev = curr
        if settled is None:
            curr.save(out / f'{label}-unsettled.png')
            raise AssertionError(f'{label}: frame did not stabilize within 30s')

        net_settled = rdp_network_bytes()
        settled.save(out / f'{label}-decoded.png')

        # Hold stationary for 3s to measure stable-frame RDP traffic and confirm stability.
        time.sleep(3.0)
        assert client.poll() is None, f'{label}: RDP client exited during stable window'
        after = capture()
        still_identical = ImageChops.difference(settled, after).getbbox() is None
        net_after = rdp_network_bytes()
        stable_delta = {k: net_after[k] - net_settled[k] for k in net_settled}

        meta = {
            'label': label,
            'profile': profile,
            'geometry': [WIDTH, HEIGHT],
            'still_identical_after_3s': still_identical,
            'connect_to_settled_rdp_bytes': net_settled,
            'stable_3s_rdp_bytes': stable_delta,
            'total_rdp_bytes': net_after,
        }
        (out / f'{label}-client.json').write_text(json.dumps(meta, indent=2) + '\n')
        print(json.dumps(meta), flush=True)
finally:
    if client and client.poll() is None:
        os.killpg(client.pid, signal.SIGTERM)
        try:
            client.wait(timeout=5)
        except subprocess.TimeoutExpired:
            os.killpg(client.pid, signal.SIGKILL)
            client.wait()
    screen.close()
