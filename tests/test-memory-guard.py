"""Unit tests for image/memory-guard.py using synthetic cgroup and /proc fixtures."""
import importlib.util
import io
import contextlib
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest

sys.dont_write_bytecode = True
SCRIPT = Path(__file__).resolve().parents[1] / 'image/memory-guard.py'


def load_module():
    assert SCRIPT.exists(), 'image/memory-guard.py does not exist'
    spec = importlib.util.spec_from_file_location('memory_guard', SCRIPT)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class MemoryGuardTests(unittest.TestCase):
    def setUp(self):
        self.mod = load_module()
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)

    def write_meminfo(self, kib):
        path = self.root / 'meminfo'
        path.write_text(f'MemTotal:       {kib} kB\nMemFree:        1024 kB\n')
        return path

    def test_cgroup_v2_parses_anon_plus_shmem_and_respects_max(self):
        v2 = self.root / 'cg2'
        v1 = self.root / 'cg1'
        v2.mkdir()
        meminfo = self.write_meminfo(64 * 1024 * 1024)
        (v2 / 'memory.max').write_text(str(8 * 1024**3) + '\n')
        (v2 / 'memory.stat').write_text('anon 5000000000\nfile 2000000000\nshmem 100000000\n')
        self.assertEqual(self.mod.read_cgroup_memory(v2, v1, meminfo), (5100000000, 8 * 1024**3))

        # Unlimited cgroup v2 ('max') disables guard.
        (v2 / 'memory.max').write_text('max\n')
        self.assertIsNone(self.mod.read_cgroup_memory(v2, v1, meminfo))

    def test_cgroup_v2_fallback_and_virtualized_meminfo_equal_limit(self):
        v2 = self.root / 'cg2'
        v1 = self.root / 'cg1'
        v2.mkdir()
        # AliKernel/LXCFS containers virtualize MemTotal == memory.max (e.g. 8 GiB).
        meminfo = self.write_meminfo(8 * 1024 * 1024)
        (v2 / 'memory.max').write_text(str(8 * 1024**3) + '\n')
        (v2 / 'memory.current').write_text('6500000000\n')
        (v2 / 'memory.stat').write_text('active_file 300000000\ninactive_file 200000000\n')
        self.assertEqual(self.mod.read_cgroup_memory(v2, v1, meminfo), (6000000000, 8 * 1024**3))

    def test_cgroup_v1_parses_total_rss_plus_shmem_and_unlimited_sentinel(self):
        v2 = self.root / 'cg2-absent'
        v1 = self.root / 'cg1'
        v1.mkdir()
        # Virtualized MemTotal == limit (8 GiB), matching Beaver AliKernel container.
        meminfo = self.write_meminfo(8 * 1024 * 1024)
        (v1 / 'memory.limit_in_bytes').write_text(str(8 * 1024**3) + '\n')
        (v1 / 'memory.stat').write_text('cache 900000000\nrss 2000000000\ntotal_rss 6100000000\ntotal_shmem 50000000\n')
        self.assertEqual(self.mod.read_cgroup_memory(v2, v1, meminfo), (6150000000, 8 * 1024**3))

        # Unlimited cgroup v1 kernel sentinel disables guard.
        (v1 / 'memory.limit_in_bytes').write_text('9223372036854771712\n')
        self.assertIsNone(self.mod.read_cgroup_memory(v2, v1, meminfo))

        # Limit strictly larger than host MemTotal disables guard.
        (v1 / 'memory.limit_in_bytes').write_text(str(16 * 1024**3) + '\n')
        self.assertIsNone(self.mod.read_cgroup_memory(v2, v1, meminfo))

    def test_find_gpu_process_rss_bytes_picks_largest_matching_uid(self):
        proc = self.root / 'proc'
        proc.mkdir()
        uid = os.getuid()
        for pid, cmd, rss_kib in (
            ('101', b'/opt/google/chrome/chrome\x00--type=renderer\x00', 900000),
            ('102', b'/opt/google/chrome/chrome\x00--type=gpu-process\x00--use-angle=swiftshader\x00', 1100000),
            ('103', b'/opt/google/chrome/chrome\x00--type=gpu-process\x00', 400000),
        ):
            p = proc / pid
            p.mkdir()
            (p / 'cmdline').write_bytes(cmd)
            (p / 'status').write_text(f'Name:\tchrome\nVmRSS:\t  {rss_kib} kB\n')
        self.assertEqual(self.mod.find_gpu_process_rss_bytes(uid, proc), (102, 1100000 * 1024))
        self.assertIsNone(self.mod.find_gpu_process_rss_bytes(uid + 1, proc))

    def test_tiered_watermarks_cooldowns_and_no_renderer_kills(self):
        limit = 8 * 1024**3
        state = {'used': int(0.60 * limit), 'gpu': (102, 500 * 1024**2), 'now': 100.0}
        calls = []

        def send_cdp(method, params=None):
            calls.append((state['now'], method, params or {}))
            return {}

        guard = self.mod.MemoryGuard(
            read_memory=lambda: (state['used'], limit),
            find_gpu_rss=lambda: state['gpu'],
            send_cdp=send_cdp,
            clock=lambda: state['now'],
        )
        with contextlib.redirect_stdout(io.StringIO()):
            # Below 72%: no action.
            self.assertIsNone(guard.step())
            self.assertEqual(calls, [])

            # >= 72%: moderate pressure + cooldown.
            state['used'] = int(0.75 * limit)
            self.assertEqual(guard.step(), 'moderate')
            state['now'] += 10.0
            self.assertIsNone(guard.step())
            state['now'] += 25.0
            self.assertEqual(guard.step(), 'moderate')

            # >= 82%: critical pressure + JS purge.
            state['used'] = int(0.84 * limit)
            self.assertEqual(guard.step(), 'critical')
            self.assertEqual(calls[-2][1:], ('Memory.simulatePressureNotification', {'level': 'critical'}))
            self.assertEqual(calls[-1][1:], ('Memory.forciblyPurgeJavaScriptMemory', {}))

            # >= 88%: 1st sample does NOT recycle GPU yet; 2nd consecutive sample DOES if GPU >= 1 GiB.
            state['used'] = int(0.90 * limit)
            state['gpu'] = (102, 1200 * 1024**2)
            state['now'] += 5.0
            # Still inside critical cooldown, 1st emergency sample -> None.
            self.assertIsNone(guard.step())
            state['now'] += 5.0
            # 2nd consecutive emergency sample + critical already sent -> recycles GPU!
            self.assertEqual(guard.step(), 'recycle-gpu')
            self.assertEqual(calls[-1][1:], ('Browser.crashGpuProcess', {}))

            # GPU cooldown prevents immediate repeat; next critical waits for critical cooldown.
            state['now'] += 35.0
            self.assertEqual(guard.step(), 'critical')

            # Never issues Target.closeTarget or Page.crash.
            methods = {m for _, m, _ in calls}
            self.assertNotIn('Target.closeTarget', methods)
            self.assertNotIn('Page.crash', methods)

            # Dropping below critical resets consecutive emergency and critical_sent gate.
            state['used'] = int(0.65 * limit)
            self.assertIsNone(guard.step())
            state['used'] = int(0.90 * limit)
            state['now'] += 400.0
            # First emergency sample triggers critical (and sets gate), does not recycle GPU on sample 1.
            self.assertEqual(guard.step(), 'critical')
            # Second sample with small GPU (< 1 GiB) skips GPU recycle.
            state['gpu'] = (102, 400 * 1024**2)
            state['now'] += 5.0
            self.assertIsNone(guard.step())

    def test_transient_cdp_error_does_not_burn_cooldown(self):
        limit = 8 * 1024**3
        now = [10.0]
        attempts = [0]

        def flaky_cdp(method, params=None):
            attempts[0] += 1
            if attempts[0] == 1:
                raise ConnectionRefusedError('CDP starting')
            return {}

        guard = self.mod.MemoryGuard(
            read_memory=lambda: (int(0.75 * limit), limit),
            find_gpu_rss=lambda: None,
            send_cdp=flaky_cdp,
            clock=lambda: now[0],
        )
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            self.assertIsNone(guard.step())
            now[0] += 5.0
            self.assertEqual(guard.step(), 'moderate')


if __name__ == '__main__':
    unittest.main()
