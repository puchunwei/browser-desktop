#!/usr/bin/env python3
"""Cgroup-aware soft-watermark memory guard using native Chrome CDP pressure APIs."""
import argparse
import json
import os
from pathlib import Path
import signal
import sys
import time
import urllib.error
import urllib.request

try:
    import websocket
except ImportError:  # pragma: no cover - optional during pure cgroup/unit tests
    websocket = None

MIB = 1024 * 1024
UNLIMITED_SENTINEL = 1 << 56


def read_host_mem_total(meminfo_path=Path('/proc/meminfo')):
    """Return host MemTotal in bytes from /proc/meminfo, or 0 if unavailable."""
    try:
        for line in meminfo_path.read_text(encoding='utf-8').splitlines():
            if line.startswith('MemTotal:'):
                parts = line.split()
                if len(parts) >= 2:
                    return int(parts[1]) * 1024
    except (OSError, ValueError):
        pass
    return 0


def _parse_stat(path):
    values = {}
    for line in path.read_text(encoding='utf-8').splitlines():
        parts = line.split()
        if len(parts) == 2:
            try:
                values[parts[0]] = int(parts[1])
            except ValueError:
                pass
    return values


def read_cgroup_memory(
    v2_root=Path('/sys/fs/cgroup'),
    v1_root=Path('/sys/fs/cgroup/memory'),
    meminfo_path=Path('/proc/meminfo'),
):
    """Return (non_reclaimable_bytes, limit_bytes) or None when container has no tighter limit."""
    host_total = read_host_mem_total(meminfo_path)

    v2_max = v2_root / 'memory.max'
    if v2_max.exists():
        try:
            raw = v2_max.read_text(encoding='utf-8').strip()
            if raw == 'max':
                return None
            limit = int(raw)
        except (OSError, ValueError):
            return None
        if limit <= 0 or limit >= UNLIMITED_SENTINEL or (host_total and limit > host_total):
            return None
        try:
            stat = _parse_stat(v2_root / 'memory.stat')
            if 'anon' in stat:
                used = stat['anon'] + stat.get('shmem', 0)
            else:
                current = int((v2_root / 'memory.current').read_text(encoding='utf-8').strip())
                used = max(0, current - stat.get('active_file', 0) - stat.get('inactive_file', 0))
            return used, limit
        except (OSError, ValueError):
            return None

    v1_limit = v1_root / 'memory.limit_in_bytes'
    if v1_limit.exists():
        try:
            limit = int(v1_limit.read_text(encoding='utf-8').strip())
        except (OSError, ValueError):
            return None
        if limit <= 0 or limit >= UNLIMITED_SENTINEL or (host_total and limit > host_total):
            return None
        try:
            stat = _parse_stat(v1_root / 'memory.stat')
            if 'total_rss' in stat:
                used = stat['total_rss'] + stat.get('total_shmem', 0)
            elif 'rss' in stat:
                used = stat['rss'] + stat.get('shmem', 0)
            else:
                usage = int((v1_root / 'memory.usage_in_bytes').read_text(encoding='utf-8').strip())
                reclaimable = stat.get('total_inactive_file', 0) + stat.get('total_active_file', 0)
                used = max(0, usage - reclaimable)
            return used, limit
        except (OSError, ValueError):
            return None

    return None


def find_gpu_process_rss_bytes(uid, proc_root=Path('/proc')):
    """Return (pid, rss_bytes) for the largest Chrome gpu-process owned by uid."""
    best = None
    try:
        entries = list(proc_root.iterdir())
    except OSError:
        return None
    for entry in entries:
        if not entry.name.isdigit():
            continue
        try:
            if entry.stat().st_uid != uid:
                continue
            args = (entry / 'cmdline').read_bytes().split(b'\0')
            if b'--type=gpu-process' not in args:
                continue
            rss_bytes = 0
            for line in (entry / 'status').read_text(encoding='utf-8', errors='replace').splitlines():
                if line.startswith('VmRSS:'):
                    parts = line.split()
                    if len(parts) >= 2:
                        rss_bytes = int(parts[1]) * 1024
                    break
        except (OSError, ValueError):
            continue
        if best is None or rss_bytes > best[1]:
            best = (int(entry.name), rss_bytes)
    return best


class CdpClient:
    """Minimal one-shot CDP browser-target command client."""

    def __init__(self, port):
        self.port = int(port)
        self._cmd_id = 0

    def call(self, method, params=None):
        if websocket is None:
            raise RuntimeError('websocket-client package is unavailable')
        with urllib.request.urlopen(f'http://127.0.0.1:{self.port}/json/version', timeout=3) as resp:
            version = json.load(resp)
        ws = websocket.create_connection(
            version['webSocketDebuggerUrl'], timeout=5, suppress_origin=True
        )
        try:
            self._cmd_id += 1
            req_id = self._cmd_id
            ws.send(json.dumps({'id': req_id, 'method': method, 'params': params or {}}))
            while True:
                reply = json.loads(ws.recv())
                if reply.get('id') == req_id:
                    if 'error' in reply:
                        raise RuntimeError(f'CDP {method} failed: {reply["error"]}')
                    return reply.get('result', {})
        finally:
            ws.close()


class MemoryGuard:
    """Evaluates cgroup memory ratio and triggers progressive native Chrome mitigation."""

    def __init__(
        self,
        read_memory,
        find_gpu_rss,
        send_cdp,
        clock=time.monotonic,
        moderate_ratio=0.72,
        critical_ratio=0.82,
        emergency_ratio=0.88,
        gpu_rss_threshold=1024 * MIB,
        moderate_cooldown=30.0,
        critical_cooldown=30.0,
        gpu_cooldown=300.0,
    ):
        self.read_memory = read_memory
        self.find_gpu_rss = find_gpu_rss
        self.send_cdp = send_cdp
        self.clock = clock
        self.moderate_ratio = moderate_ratio
        self.critical_ratio = critical_ratio
        self.emergency_ratio = emergency_ratio
        self.gpu_rss_threshold = gpu_rss_threshold
        self.moderate_cooldown = moderate_cooldown
        self.critical_cooldown = critical_cooldown
        self.gpu_cooldown = gpu_cooldown

        self.last_moderate = float('-inf')
        self.last_critical = float('-inf')
        self.last_gpu_recycle = float('-inf')
        self.consecutive_emergency = 0
        self.critical_sent_since_below_critical = False

    def step(self):
        sample = self.read_memory()
        if not sample:
            return None
        used, limit = sample
        if limit <= 0:
            return None
        ratio = used / limit
        now = self.clock()

        if ratio >= self.emergency_ratio:
            self.consecutive_emergency += 1
        else:
            self.consecutive_emergency = 0

        if ratio < self.critical_ratio:
            self.critical_sent_since_below_critical = False

        if (
            ratio >= self.emergency_ratio
            and self.consecutive_emergency >= 2
            and self.critical_sent_since_below_critical
            and now - self.last_gpu_recycle >= self.gpu_cooldown
        ):
            gpu = self.find_gpu_rss()
            if gpu and gpu[1] >= self.gpu_rss_threshold:
                try:
                    self.send_cdp('Browser.crashGpuProcess', {})
                except Exception as exc:
                    print(f'memory-guard: CDP Browser.crashGpuProcess skipped ({exc})', file=sys.stderr, flush=True)
                    return None
                self.last_gpu_recycle = now
                print(
                    f'memory-guard: recycled SwiftShader gpu-process pid={gpu[0]} '
                    f'rss={gpu[1] // MIB}MiB at {used // MIB}/{limit // MIB}MiB ({ratio:.0%})',
                    flush=True,
                )
                return 'recycle-gpu'

        if ratio >= self.critical_ratio and now - self.last_critical >= self.critical_cooldown:
            try:
                self.send_cdp('Memory.simulatePressureNotification', {'level': 'critical'})
                self.send_cdp('Memory.forciblyPurgeJavaScriptMemory', {})
            except Exception as exc:
                print(f'memory-guard: CDP critical pressure skipped ({exc})', file=sys.stderr, flush=True)
                return None
            self.last_critical = now
            self.last_moderate = now
            self.critical_sent_since_below_critical = True
            print(
                f'memory-guard: sent critical memory pressure at {used // MIB}/{limit // MIB}MiB ({ratio:.0%})',
                flush=True,
            )
            return 'critical'

        if ratio >= self.moderate_ratio and now - self.last_moderate >= self.moderate_cooldown:
            try:
                self.send_cdp('Memory.simulatePressureNotification', {'level': 'moderate'})
            except Exception as exc:
                print(f'memory-guard: CDP moderate pressure skipped ({exc})', file=sys.stderr, flush=True)
                return None
            self.last_moderate = now
            print(
                f'memory-guard: sent moderate memory pressure at {used // MIB}/{limit // MIB}MiB ({ratio:.0%})',
                flush=True,
            )
            return 'moderate'

        return None


def serve(poll_seconds=5.0):
    running = True

    def stop(signum, frame):
        nonlocal running
        running = False

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)

    mode = os.environ.get('BROWSER_MEMORY_GUARD', 'auto')
    if mode == 'off':
        print('memory-guard: disabled (BROWSER_MEMORY_GUARD=off)', flush=True)
        while running:
            time.sleep(min(poll_seconds, 60.0))
        return 0

    initial = read_cgroup_memory()
    if initial is None:
        print('memory-guard: no tighter cgroup memory limit detected; standing by', flush=True)
        while running:
            time.sleep(min(poll_seconds, 60.0))
        return 0

    used, limit = initial
    cdp_port = int(os.environ.get('CDP_INTERNAL_PORT') or os.environ.get('CDP_PORT') or '9222')
    uid = os.getuid()
    print(
        f'memory-guard: watching cgroup budget {limit // MIB}MiB '
        f'(initial={used // MIB}MiB, cdp=127.0.0.1:{cdp_port})',
        flush=True,
    )
    client = CdpClient(cdp_port)
    guard = MemoryGuard(
        read_memory=read_cgroup_memory,
        find_gpu_rss=lambda: find_gpu_process_rss_bytes(uid),
        send_cdp=client.call,
    )
    while running:
        guard.step()
        deadline = time.monotonic() + poll_seconds
        while running and time.monotonic() < deadline:
            time.sleep(0.5)
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('command', choices=('serve', 'status'))
    args = parser.parse_args()
    if args.command == 'status':
        info = read_cgroup_memory()
        print(json.dumps({'cgroup': info}))
        return 0
    return serve()


if __name__ == '__main__':
    sys.exit(main())
