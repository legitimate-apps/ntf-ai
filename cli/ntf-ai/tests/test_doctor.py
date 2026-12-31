# SPDX-License-Identifier: MIT
import contextlib
import io
import json
import os
from pathlib import Path
import socket
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, os.environ.get('NTF_CLI_DIR', str(Path(__file__).resolve().parents[1])))
import ntf_ai as n


class Server(n.Client):
    def _request(self, method, url, **kwargs):
        self.requests.append((method, url))
        if '/capabilities' in url:
            return io.BytesIO(b'{"version":1}')
        if self.error:
            raise self.error
        return io.BytesIO()


class DoctorTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.addCleanup(os.chdir, os.getcwd())
        project = self.home / 'project'
        project.mkdir()
        os.chdir(project)
        self.env = dict(HOME=tmp.name, XDG_CONFIG_HOME=str(self.home / 'xdg'))
        self.path = Path(n.config_path(self.env))
        self.cfg = dict(topic='privateTopic', token='privateToken',
                        topics={'privateTopic': dict(e2e=True, password='privatePassword')})
        self.error = None
        self.requests = []

    def doctor(self, *args, code=0):
        def client(*a, **kw):
            server = Server(*a, **kw)
            server.requests, server.error = self.requests, self.error
            return server
        out, err = io.StringIO(), io.StringIO()
        with patch.object(n, 'Client', client), contextlib.redirect_stderr(err):
            result = n.main(['doctor', *args], io.StringIO(), out, self.env)
        self.assertNotIn('private', out.getvalue() + err.getvalue())
        self.assertEqual(result, code, out.getvalue())
        return out.getvalue()

    def test_read_only_and_hooks(self):
        n.write_config(self.cfg, str(self.path))
        for agent, filename in [('claude', 'settings.json'), ('codex', 'hooks.json')]:
            entries = n.hook_entries(f'ntf hook {agent} --topic privateTopic', 60, agent=agent)
            data, _ = n.merge_hooks({}, entries, agent)
            base = self.home if agent == 'claude' else Path.cwd()
            n.write_config(data, str(base / ('.' + agent) / filename))
        result = json.loads(self.doctor('--json', '--server', 'example.org'))
        self.assertTrue(result['ok'])
        passed = {c['name'] for c in result['checks'] if c['status'] == 'pass'}
        self.assertTrue({'claude', 'codex', 'poll', 'e2e', 'config'} <= passed)
        self.assertEqual(self.requests, [('GET', 'https://example.org/v1/ntfyme/capabilities'),
                                         ('GET', 'https://example.org/privateTopic/json?poll=1&since=latest')])

    def test_required_settings(self):
        self.assertIn('--topic', self.doctor(code=1).splitlines()[0])
        del self.cfg['topics']['privateTopic']['password']
        n.write_config(self.cfg, str(self.path))
        self.assertIn('NTF_TOPIC_PASSWORD', self.doctor(code=1).splitlines()[0])
        self.env['CUSTOM'] = 'privatePassword'
        self.assertIn('looks fine', self.doctor('--password-env', 'CUSTOM').splitlines()[0])
        password = self.home / 'password'
        password.write_text('privatePassword\n')
        self.assertTrue(json.loads(self.doctor('--json', '--password-file', str(password)))['ok'])
        self.path.write_text('{privateToken')
        self.assertFalse(json.loads(self.doctor('--json', code=1))['ok'])

    @unittest.skipIf(os.name == 'nt', 'POSIX permissions')
    def test_permissions(self):
        n.write_config(self.cfg, str(self.path))
        self.path.chmod(0o644)
        self.assertIn('chmod 600', self.doctor())

    def test_failures_and_login_precedence(self):
        n.write_config(self.cfg, str(self.path))
        self.error = n.NtfError('privateTopic privateToken privatePassword')
        self.error.status = 401
        self.assertIn('401 using token in config file', self.doctor(code=1))
        self.env['NTF_TOKEN'] = 'privateEnv'
        self.error.status = 403
        self.assertIn('403 using NTF_TOKEN environment', self.doctor('--json', code=1))
        self.assertIn('--token flag', self.doctor('--token', 'privateFlag', code=1))
        self.path.unlink()
        del self.env['NTF_TOKEN']
        self.assertIn('--user flag', self.doctor('--user', 'privateName:privatePassword',
                                                 '--topic', 'privateTopic', code=1))
        self.error = socket.gaierror('privateToken')
        self.assertIn('DNS', self.doctor('--topic', 'privateTopic', code=1))
