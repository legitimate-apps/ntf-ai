# SPDX-License-Identifier: MIT
"""ntf 0.6.1: ntf runs on Windows.

0.6.0 imported fcntl at the top, so on Windows every command died with ModuleNotFoundError before doing anything. The
ask ledger now locks with msvcrt there. `ntf setup` keeps a file's own line endings instead of rewriting an LF
AGENTS.md as CRLF, and saving a download looks for a planted symlink first, since Windows' exclusive create follows one.
These tests run on any OS; the Windows suite on a real PC is the end-to-end check.
"""
import errno
import importlib.util
import json
import os
from pathlib import Path
import sys
import tempfile
import types
import unittest
from unittest.mock import patch

CLI = Path(os.environ.get('NTF_CLI_DIR', str(Path(__file__).resolve().parents[1]))) / 'ntf_ai.py'
sys.path.insert(0, str(CLI.parent))
import ntf_ai as n  # noqa: E402


def load_without_fcntl(fake_msvcrt):
    """Import a fresh copy of ntf_ai.py the way Windows does: no fcntl module, an msvcrt module."""
    spec = importlib.util.spec_from_file_location('ntf_ai_windows', CLI)
    mod = importlib.util.module_from_spec(spec)
    with patch.dict(sys.modules, {'fcntl': None, 'msvcrt': fake_msvcrt}):
        spec.loader.exec_module(mod)
    return mod


class FakeMsvcrt(types.ModuleType):
    LK_LOCK = 1

    def __init__(self, timeouts=0):
        super().__init__('msvcrt')
        self.calls, self.timeouts = [], timeouts

    def locking(self, fd, mode, nbytes):
        self.calls.append((mode, nbytes))
        if self.timeouts:
            self.timeouts -= 1
            raise OSError(errno.EDEADLK, 'Resource deadlock avoided')


class WindowsImportTests(unittest.TestCase):
    def test_imports_and_records_an_ask_without_fcntl(self):
        fake = FakeMsvcrt()
        mod = load_without_fcntl(fake)
        self.assertEqual(mod.VERSION, '0.10.0')
        self.assertIsNone(mod.fcntl)
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, 'asks.jsonl')
            mod._record_ask(dict(id='R', asked_at=1000, topic='t'), path=path, now=1000)
            rows = [json.loads(x) for x in Path(path).read_text(encoding='utf-8').splitlines()]
        self.assertEqual([r['id'] for r in rows], ['R'])
        self.assertEqual(fake.calls, [(FakeMsvcrt.LK_LOCK, 1)])

    def test_lock_keeps_waiting_past_msvcrt_timeouts_but_raises_other_errors(self):
        fake = FakeMsvcrt(timeouts=2)  # LK_LOCK gives up after ~10 s with EDEADLK; flock would keep waiting
        mod = load_without_fcntl(fake)
        with tempfile.TemporaryFile('a+') as f:
            mod._lock_exclusive(f)
        self.assertEqual(len(fake.calls), 3)

        def broken(fd, mode, nbytes):
            raise OSError(errno.EBADF, 'Bad file descriptor')
        fake.locking = broken
        with tempfile.TemporaryFile('a+') as f, self.assertRaises(OSError):
            mod._lock_exclusive(f)


class SetupLineEndingTests(unittest.TestCase):
    def test_apply_plan_keeps_crlf_and_lf_and_new_files_get_lf(self):
        with tempfile.TemporaryDirectory() as tmp:
            crlf, lf, new = (os.path.join(tmp, x) for x in ('crlf.md', 'lf.md', os.path.join('sub', 'new.md')))
            Path(crlf).write_bytes(b'# Old\r\nline\r\n')
            Path(lf).write_bytes(b'# Old\nline\n')
            n.apply_plan([('write', p, '# New\nline\nntf\n', None) for p in (crlf, lf, new)])
            self.assertEqual(Path(crlf).read_bytes(), b'# New\r\nline\r\nntf\r\n')
            self.assertEqual(Path(lf).read_bytes(), b'# New\nline\nntf\n')
            self.assertEqual(Path(new).read_bytes(), b'# New\nline\nntf\n')


class ReserveSymlinkTests(unittest.TestCase):
    def test_reserve_never_writes_through_a_planted_symlink(self):
        with tempfile.TemporaryDirectory() as tmp:
            inbox, outside = os.path.join(tmp, 'inbox'), os.path.join(tmp, 'outside.txt')
            os.makedirs(inbox)
            try:
                os.symlink(outside, os.path.join(inbox, 'photo.png'))  # dangling: points at a file not yet made
            except (OSError, NotImplementedError):
                self.skipTest('this account cannot create symlinks')
            with patch.object(n.os.path, 'lexists', wraps=os.path.lexists) as looked:
                path, f = n._reserve(inbox, 'photo.png')
                f.close()
            self.assertEqual(os.path.basename(path), 'photo-1.png')
            self.assertFalse(os.path.exists(outside))
            self.assertTrue(looked.called)


if __name__ == '__main__':
    unittest.main()
