# SPDX-License-Identifier: MIT
"""ntf 0.10.0: `ntf connect` shows a code, notif 1.48 hands the topic over, and nothing secret is printed.

The code and the handover are a contract with the app (ntfyTests/AgentConnectTests.swift holds the same vector).
"""
import contextlib
import io
import json
import os
from pathlib import Path
import stat
import sys
import tempfile
import unittest
from unittest.mock import patch
sys.path.insert(0, os.environ.get('NTF_CLI_DIR', str(Path(__file__).resolve().parents[1])))
import ntf_ai as n

SECRET = 'AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8'  # bytes 0...31
TOPIC = 'pair-ea866a757e4c38babfa8127cbe9a409d'
HELLO = 'hello-e766b109f42242923a11342c6508a82d'
NEW = dict(v=1, server='https://ntf-ai.app', topic='prv_new', password='topic secret', token='tk_new')


class Contract(unittest.TestCase):
    def test_the_code_the_app_reads(self):
        self.assertEqual(n.b64url(bytes(range(32))), SECRET)
        self.assertEqual(n.connect_link(SECRET, 'Claude Code'),
                         'https://ntf-ai.app/docs/agents#connect-v1=' + SECRET + '&as=Claude%20Code')
        self.assertEqual(n.connect_topic(SECRET), TOPIC)
        self.assertEqual(n.connect_hello(SECRET), HELLO)
        n.qr_matrix(n.connect_link(SECRET, 'N' * 32))  # the longest name still fits a code

    def test_a_handover_is_checked_before_it_is_used(self):
        self.assertEqual(n.parse_handover(json.dumps(NEW)), {k: NEW[k] for k in ('server', 'topic', 'password', 'token')})
        self.assertIsNone(n.parse_handover(json.dumps(dict(v=1, server='https://ntfy.sh', topic='t')))['token'])
        for bad in ('[]', 'x', json.dumps(dict(NEW, v=2)), json.dumps(dict(NEW, topic='a/b')), json.dumps(dict(NEW, token='a\nb')),
                    json.dumps(dict(NEW, server='file:///etc')), json.dumps(dict(NEW, server=None)), json.dumps(dict(NEW, password=1))):
            with self.subTest(bad=bad), self.assertRaises(n.NtfError):
                n.parse_handover(bad)


class Connect(unittest.TestCase):
    def setUp(self):
        self.home = tempfile.mkdtemp()
        self.path = os.path.join(self.home, '.config', 'ntf-ai', 'config.json')
        self.sent = []

    def connect(self, *argv, old=None, handover=NEW, refuse=None, env=()):
        if old is not None:
            n.write_config(old, self.path)
        test = self

        def stream(client, topics, since, deadline, clock=None):
            yield dict(event='open')
            if handover is None:
                test.now += 9999
                return
            key = n.derive_topic_key(SECRET, client.server, topics[0])
            yield dict(event='message', message='not for us')
            yield dict(event='message', message=n.encrypt_jwe(bytes(32), b'{}'))
            yield dict(event='message', message=n.encrypt_jwe(key, json.dumps(handover).encode()))

        def request(client, method, url, data=None, headers=None, timeout=None):
            if refuse:
                e = n.NtfError('refused')
                e.status = refuse
                raise e
            test.sent.append((client, json.loads(data)))
            return contextlib.nullcontext(io.BytesIO(b'{"id":"H1"}'))

        self.now = 0.0
        out, err = io.StringIO(), io.StringIO()
        wait = n.wait_for_handover
        with patch.object(n.Client, 'stream', stream), patch.object(n.Client, '_request', request), \
                patch.object(n.secrets, 'token_bytes', lambda size: bytes(range(size))), \
                patch.object(n, 'wait_for_handover', lambda c, t, k, d, r: wait(c, t, k, 100, r, clock=lambda: test.now)), \
                contextlib.redirect_stderr(err):
            code = n.main(['connect', '--no-open', *argv], stdout=out, env={'HOME': self.home, **dict(env)})
        self.printed = out.getvalue() + err.getvalue()
        self.assertNotIn('\033', self.printed)  # colors only on a terminal
        return code

    def test_saves_the_topic_says_hello_and_prints_no_secret(self):
        self.assertEqual(self.connect('--as', 'Claude Code'), 0)
        saved = json.loads(Path(self.path).read_text())
        self.assertEqual(saved, dict(server='https://ntf-ai.app', topic='prv_new', token='tk_new',
                                     topics={'prv_new': {'password': 'topic secret'}}))
        self.assertEqual(stat.S_IMODE(os.stat(self.path).st_mode), 0o600)
        client, hello = self.sent[0]
        self.assertEqual(client.auth, 'Bearer tk_new')
        inner = json.loads(n.decrypt_jwe(n.derive_topic_key('topic secret', NEW['server'], 'prv_new'), hello['message']))
        self.assertEqual((inner['message'], inner['tags']), ('Claude Code is connected.', ['@Claude Code', 'agent']))
        self.assertEqual(hello['sequence_id'], HELLO)  # the app takes no other message for the hello
        for secret in ('topic secret', 'tk_new', 'prv_new', TOPIC):
            self.assertNotIn(secret, self.printed)
        self.assertIn(n.connect_link(SECRET, 'Claude Code') + '\n', self.printed)  # for someone reading on the phone itself

    def test_later_commands_use_what_was_saved_for_that_topic_only(self):
        self.connect()
        s = n.resolve(n.build_parser().parse_args(['send', 'x']), {'HOME': self.home})
        self.assertEqual((s['topic'], s['token']), ('prv_new', 'tk_new'))
        client = n.Client(s['server'])
        self.assertEqual(n.configure_encryption(client, s, 'prv_new').topic_password, 'topic secret')
        self.assertFalse(client.e2e_strict)  # buttons stay
        self.assertIsNone(n.configure_encryption(n.Client(s['server']), s, 'other').topic_password)
        self.assertEqual(n.configure_encryption(n.Client(s['server']), dict(s, topic_password='given'), 'prv_new').topic_password, 'given')

    def test_an_old_login_never_goes_with_the_new_server(self):
        old = dict(server='https://old.example', topic='old', token='tk_old', user='a:b', avatar='https://x/y.png',
                   topics={'old': {'e2e': True}})
        self.assertEqual(self.connect(old=old, handover=dict(v=1, server='https://ntfy.sh', topic='plain')), 0)
        self.assertEqual(json.loads(Path(self.path).read_text()),
                         dict(server='https://ntfy.sh', topic='plain', avatar='https://x/y.png', topics={'old': {'e2e': True}}))
        self.assertEqual(json.loads(Path(self.path + '.bak').read_text()), old)
        self.assertEqual(stat.S_IMODE(os.stat(self.path + '.bak').st_mode), 0o600)
        self.assertIsNone(self.sent[0][0].auth)

    def test_nothing_is_saved_when_the_hello_is_refused_or_nobody_scans(self):
        old = dict(server='https://old.example', topic='old')
        self.assertEqual(self.connect(old=old, refuse=403), 1)
        self.assertEqual(self.connect('--json', handover=None), 4)
        self.assertIn('"timeout"', self.printed)
        self.assertEqual(json.loads(Path(self.path).read_text()), old)

    def test_says_when_the_environment_wins(self):
        self.connect(env={'NTF_TOPIC': 'other'}.items())
        self.assertIn('NTF_TOPIC is set here', self.printed)


class Page(unittest.TestCase):
    def test_opens_on_a_screen_only_and_the_folder_is_private(self):
        self.assertEqual(n.screen_opener({}, 'darwin'), ['open'])
        self.assertIsNone(n.screen_opener({'SSH_CONNECTION': '1'}, 'darwin'))
        self.assertIsNone(n.screen_opener({}, 'linux'))
        ran = []
        with patch.object(n, 'screen_opener', lambda env: ['open']):
            folder = n.show_connect_page(n.connect_link(SECRET), {}, runner=lambda c, **k: ran.append(c) or
                                         type('R', (), dict(returncode=0)))
            self.assertEqual(stat.S_IMODE(os.stat(folder).st_mode), 0o700)
            self.assertIn('data:image/png', Path(ran[0][-1]).read_text())
            n.shutil.rmtree(folder)
            self.assertIsNone(n.show_connect_page('x', {}, runner=lambda c, **k: type('R', (), dict(returncode=1))))


if __name__ == '__main__':
    unittest.main()
