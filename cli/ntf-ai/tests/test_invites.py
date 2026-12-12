"""Topic invitations (topic-v1, from ntf 0.8.0): the wire contract in notes/legs/notif-topics-2026-12-10/STATE-invites.md.
No network: publishing goes through a patched Client._request."""
import base64
import contextlib
import io
import json
import os
import pathlib
import sys
import tempfile
import unittest
from unittest.mock import patch
sys.path.insert(0, os.environ.get('NTF_CLI_DIR', str(pathlib.Path(__file__).resolve().parents[1])))
import ntf_ai as n


class FakeResponse(io.BytesIO):
    def __enter__(self): return self
    def __exit__(self, *a): return False


class Capture:
    """Stands in for Client._request: records each POST body and answers like ntfy."""
    def __init__(self): self.calls = []
    def __call__(self, client, method, url, data=None, headers=None, **kw):
        body = json.loads(data.decode('utf-8'))
        self.calls.append(dict(method=method, url=url, body=body, headers=headers or {}, auth=client.auth))
        return FakeResponse(json.dumps(dict(id='msg0001', time=1000, event='message',
                                            sequence_id=body.get('sequence_id'))).encode())


def run_cli(argv, env=None):
    cap, out, err = Capture(), io.StringIO(), io.StringIO()
    with tempfile.TemporaryDirectory() as home:
        e = dict(HOME=home, XDG_CONFIG_HOME=os.path.join(home, 'cfg'))
        e.update(env or {})
        with patch.object(n.Client, '_request', lambda self, *a, **k: cap(self, *a, **k)), \
                contextlib.redirect_stderr(err):
            code = n.main(argv, stdin=io.StringIO(''), stdout=out, env=e)
    return code, out.getvalue(), err.getvalue(), cap.calls


class Contract(unittest.TestCase):
    def test_compact_json_key_order_and_round_trip(self):
        inv = n.build_invite('https://NTFY.sh/', 'build-alerts', name='Build alerts', note='Fails only', icon='🔔')
        raw = '{"v":1,"server":"https://ntfy.sh","topic":"build-alerts","name":"Build alerts","icon":"🔔","note":"Fails only"}'
        self.assertEqual(n.compact_json(inv), raw)
        enc = n.encode_invite(inv)
        self.assertEqual(enc, base64.urlsafe_b64encode(raw.encode()).decode().rstrip('='))
        self.assertNotIn('=', enc)
        self.assertEqual(n.decode_invite(enc), inv)
        bare = n.build_invite('https://ntfy.sh', 't')
        self.assertEqual(n.compact_json(bare), '{"v":1,"server":"https://ntfy.sh","topic":"t"}')
        self.assertEqual(n.decode_invite(n.encode_invite(bare)), bare)

    def test_decode_ignores_unknown_keys_and_refuses_other_versions(self):
        enc = lambda d: base64.urlsafe_b64encode(json.dumps(d).encode()).decode().rstrip('=')
        self.assertEqual(n.decode_invite(enc({'v': 1, 'server': 'https://ntfy.sh', 'topic': 't', 'x': 9})),
                         {'v': 1, 'server': 'https://ntfy.sh', 'topic': 't'})
        for v in (2, '1', True, None):
            with self.subTest(v=v), self.assertRaises(n.NtfError):
                n.decode_invite(enc({'v': v, 'server': 'https://ntfy.sh', 'topic': 't'}))
        for bad in ('', 'not base64!', enc([1])):
            with self.subTest(bad=bad), self.assertRaises(n.NtfError):
                n.decode_invite(bad)

    def test_oversize_refused(self):
        big = '\U0001F600' * 200                  # 200 characters, 800 bytes
        n.build_invite('https://ntfy.sh', 't', note=big)  # under 1024 alone
        with self.assertRaises(n.NtfError) as cm:
            n.build_invite('https://ntfy.sh', 't', note=big, name='\U0001F600' * 40)
        self.assertEqual(cm.exception.code, n.EXIT_USAGE)
        self.assertIn('1024', str(cm.exception))

    def test_bad_servers_refused(self):
        for spec in ('https://user:pw@ntfy.sh/t', 'https://tok@ntfy.sh/t', 'ntfy.sh/t?auth=abc', 'https://ntfy.sh/t#x',
                     'ftp://ntfy.sh/t', 'https:///t', 'http://:80/t', 'https://ntfy.sh:99999/t', 'ntfy.sh',
                     'https://ntfy.sh/', 'https://nt fy.sh/t', 'https://ntfy.sh:0/t', 'https://h/a//b/t',
                     'https://h/../t'):
            with self.subTest(spec=spec), self.assertRaises(n.NtfError) as cm:
                n.invite_target(spec, 'https://ntf-ai.app')
            self.assertEqual(cm.exception.code, n.EXIT_USAGE)
        with self.assertRaises(n.NtfError) as cm:
            n.invite_target('https://u:secretpw@ntfy.sh/t', 'https://ntf-ai.app')
        self.assertNotIn('secretpw', str(cm.exception))
        with self.assertRaises(n.NtfError):  # a configured server with credentials is never invited either
            n.invite_target('t', 'https://u:p@ntfy.example.com')
        with self.assertRaises(n.NtfError):
            n.build_invite('https://ntfy.example.com/' + 'p' * 200, 't')

    def test_server_forms(self):
        cases = {'t1': ('https://ntf-ai.app', 't1'),
                 'ntfy.sh/t2': ('https://ntfy.sh', 't2'),
                 'HTTP://Example.COM:8080/ntfy/t3/': ('http://example.com:8080/ntfy', 't3'),
                 'https://ntfy.sh/t4': ('https://ntfy.sh', 't4')}
        for spec, want in cases.items():
            with self.subTest(spec=spec):
                self.assertEqual(n.invite_target(spec, 'https://ntf-ai.app'), want)

    def test_bad_and_reserved_topics_refused(self):
        for topic in ('', 'a b', 'x' * 65, 'ü', 'a.b', 'docs', 'static', 'file', 'app', 'metrics', 'account',
                      'settings', 'signup', 'login', 'v1'):
            with self.subTest(topic=topic), self.assertRaises(n.NtfError):
                n.build_invite('https://ntfy.sh', topic)
        n.build_invite('https://ntfy.sh', 'x' * 64)

    def test_name_note_icon_limits(self):
        for kw in (dict(name=''), dict(name='x' * 41), dict(name='a\nb'), dict(name='a b'), dict(note=''),
                   dict(note='x' * 201), dict(note='a\x07b'), dict(icon='ab'), dict(icon='🔔🔔'), dict(icon='→'),
                   dict(icon='')):
            with self.subTest(kw=kw), self.assertRaises(n.NtfError):
                n.build_invite('https://ntfy.sh', 't', **kw)
        for icon in ('🔔', '❤️', '🇺🇸', '👨🏻‍💻', '1️⃣', '⚡'):
            self.assertEqual(n.build_invite('https://ntfy.sh', 't', icon=icon)['icon'], icon)
        self.assertEqual(n.build_invite('https://ntfy.sh', 't', name='x' * 40, note='y\nz')['note'], 'y\nz')

    def test_title_and_body(self):
        inv = n.build_invite('https://ntfy.sh', 'build-alerts', name='Build alerts', note='Failures only')
        self.assertEqual(n.invite_text(inv), ('New topic: Build alerts',
            'Failures only\n\nTopic: build-alerts\nServer: https://ntfy.sh\n'
            'To join, subscribe to build-alerts on https://ntfy.sh.'))
        self.assertEqual(n.invite_text(n.build_invite('https://ntfy.sh', 'build-alerts')), ('New topic: build-alerts',
            'Topic: build-alerts\nServer: https://ntfy.sh\nTo join, subscribe to build-alerts on https://ntfy.sh.'))

    def test_exact_actions(self):
        inv = n.build_invite('https://ntfy.sh', 'build-alerts')
        url = 'https://ntf-ai.app/docs/agents#topic-v1=' + n.encode_invite(inv)
        http = lambda label, body: {'action': 'http', 'label': label, 'url': 'https://ntf-ai.app/carry', 'method': 'POST',
                                    'headers': {'X-Tags': 're-0123abcd4567ef89,ans', 'X-Priority': '1'},
                                    'body': body, 'clear': True}
        self.assertEqual(n.invite_actions('https://ntf-ai.app/carry', '0123abcd4567ef89', inv),
                         [{'action': 'view', 'label': 'Join in notif', 'clear': False, 'url': url},
                          http('Join', 'join'), http('Dismiss', 'dismiss')])
        self.assertEqual(n.invite_actions('https://ntf-ai.app/carry', '0123abcd4567ef89', inv, encrypted=True),
                         [{'action': 'view', 'label': 'Join in notif', 'clear': False, 'url': url}])


class Cli(unittest.TestCase):
    def test_invite_publishes_the_contract_without_credentials(self):
        code, out, err, calls = run_cli(['--json', 'topic', 'invite', '--to', 'carry', '--token', 'tk_secret123',
                                         'https://ntfy.sh/build-alerts', '--name', 'Build alerts', '--icon', '🔔'])
        self.assertEqual(code, 0, err)
        self.assertEqual(len(calls), 1)
        body = calls[0]['body']
        res = json.loads(out)
        seq = body['sequence_id']
        self.assertRegex(seq, r'^[0-9a-f]{16}$')
        self.assertEqual((res['id'], res['sequence_id'], res['server'], res['topic']),
                         ('msg0001', seq, 'https://ntfy.sh', 'build-alerts'))
        self.assertEqual(calls[0]['url'], 'https://ntf-ai.app/')
        self.assertEqual(body['topic'], 'carry')
        self.assertEqual(body['title'], 'New topic: Build alerts')
        self.assertNotIn('tags', body)
        self.assertNotIn('priority', body)
        self.assertEqual([a['label'] for a in body['actions']], ['Join in notif', 'Join', 'Dismiss'])
        self.assertEqual(body['actions'][1]['headers']['X-Tags'], f're-{seq},ans')
        self.assertEqual(body['actions'][1]['url'], 'https://ntf-ai.app/carry')
        self.assertNotIn('tk_secret123', json.dumps(body))
        self.assertEqual(calls[0]['auth'], 'Bearer tk_secret123')  # the token only authenticates the publish

    def test_bare_topic_uses_the_configured_server_and_saved_topic(self):
        code, out, err, calls = run_cli(['topic', 'invite', 'deploys'],
                                        env={'NTF_SERVER': 'https://ntfy.example.com', 'NTF_TOPIC': 'mine'})
        self.assertEqual(code, 0, err)
        self.assertEqual(calls[0]['body']['topic'], 'mine')
        inv = n.decode_invite(calls[0]['body']['actions'][0]['url'].split('#topic-v1=')[1])
        self.assertEqual((inv['server'], inv['topic']), ('https://ntfy.example.com', 'deploys'))
        self.assertIn('https://ntfy.example.com/deploys', out)

    def test_usage_errors_send_nothing(self):
        for argv in (['topic', 'invite', '--to', 'c', 'https://u:p@ntfy.sh/t'], ['topic', 'invite', 'ntfy.sh/docs'],
                     ['topic', 'invite', '--to', 'c', 't', '--icon', 'xy'], ['topic', 'invite', 't'],
                     ['topic', 'new', '--name', 'x']):
            with self.subTest(argv=argv):
                code, out, err, calls = run_cli(argv)
                self.assertEqual(code, n.EXIT_USAGE, err)
                self.assertEqual(calls, [])

    def test_encrypted_carrying_topic_has_no_http_buttons(self):
        code, out, err, calls = run_cli(['--json', 'topic', 'invite', '--to', 'carry', 'ntfy.sh/t'],
                                        env={'NTF_TOPIC_PASSWORD': 'pw'})
        self.assertEqual(code, 0, err)
        outer = calls[0]['body']
        self.assertNotIn('actions', outer)
        self.assertTrue(n.looks_encrypted(outer['message']))
        inner = json.loads(n.decrypt_jwe(n.derive_topic_key('pw', 'https://ntf-ai.app', 'carry'), outer['message']))
        self.assertEqual([a['action'] for a in inner['actions']], ['view'])
        self.assertEqual(json.loads(out)['buttons'], False)

    def test_topic_new_invite(self):
        code, out, err, calls = run_cli(['--json', 'topic', 'new', '--invite', 'carry', '--name', 'Deploys'])
        self.assertEqual(code, 0, err)
        info = json.loads(out)
        inv = n.decode_invite(calls[0]['body']['actions'][0]['url'].split('#topic-v1=')[1])
        self.assertEqual(inv, {'v': 1, 'server': 'https://ntf-ai.app', 'topic': info['topic'], 'name': 'Deploys'})
        self.assertEqual(info['invitation']['sequence_id'], calls[0]['body']['sequence_id'])


class Mcp(unittest.TestCase):
    def test_invite_tool_is_off_by_default(self):
        self.assertNotIn('invite_topic', [t['name'] for t in n.mcp_tools()])
        self.assertIn('invite_topic', [t['name'] for t in n.mcp_tools(True)])
        s = n.resolve(n.build_parser().parse_args(['mcp']), env={}, cfg={})
        self.assertFalse(s['mcp_invites'])
        self.assertTrue(n.resolve(n.build_parser().parse_args(['mcp']), env={'NTF_MCP_INVITES': '1'}, cfg={})['mcp_invites'])
        off = n.McpServer(dict(s, topic='carry'), out=io.StringIO())
        with self.assertRaises(n.NtfError):
            off.run_tool('invite_topic', {'topic': 'ntfy.sh/t'}, None, None)

    def test_invite_tool_when_enabled(self):
        s = n.resolve(n.build_parser().parse_args(['mcp']), env={'NTF_MCP_INVITES': '1', 'NTF_TOPIC': 'carry'}, cfg={})
        cap = Capture()
        with patch.object(n.Client, '_request', lambda self, *a, **k: cap(self, *a, **k)):
            res = n.McpServer(s, out=io.StringIO()).run_tool('invite_topic', {'topic': 'ntfy.sh/t', 'icon': '🔔'}, None, None)
        self.assertEqual(res['structuredContent']['topic'], 't')
        self.assertEqual(cap.calls[0]['body']['topic'], 'carry')


if __name__ == '__main__':
    unittest.main()
