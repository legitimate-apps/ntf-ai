# SPDX-License-Identifier: MIT
"""ntf 0.7.0: approve Claude Code's permission prompts from the phone (`ntf hook install claude`).

Claude Code runs `ntf hook claude` for each PermissionRequest at the same moment it shows the terminal dialog. The
phone gets what Claude wants to do with Approve and Deny; a decision printed on stdout closes the dialog, and printing
nothing leaves the dialog in charge. These tests pin what must never go wrong: only the question's own random Approve
key allows, a timeout or error never allows (or denies), a terminal answer or deadline withdraws the phone question,
and installing keeps every other hook. The end-to-end run against a real Claude Code session is in the leg's evidence.
"""
import contextlib
import io
import json
import os
from pathlib import Path
import sys
import tempfile
import threading
import unittest
from unittest.mock import patch
sys.path.insert(0, os.environ.get('NTF_CLI_DIR', str(Path(__file__).resolve().parents[1])))
import ntf_ai as n

ASKED = 1000
APPROVE, DENY = 'approve-' + 'a' * 32, 'deny-' + 'a' * 32
EVENT = dict(hook_event_name='PermissionRequest', cwd='/home/me/shop', session_id='S', tool_name='Bash',
             tool_input=dict(command='rm -rf build && make', description='Clean build'),
             transcript_path='/nonexistent/S.jsonl')


class FakeClient:
    """Enough of ntf_ai.Client for ask(): records publishes and DELETEs, streams the rows a test gives it."""
    server = 'https://ntf-ai.app'

    def __init__(self, rows=(), encrypted=True, authenticated=()):
        self.rows, self.calls, self.deleted = list(rows), [], []
        self.topic_password = 'pw' if encrypted else None
        self.e2e_strict = True  # a topic configured e2e: the hook must still keep its lock-screen buttons
        self.authenticated = set(authenticated)
        self.ledger_file = os.path.join(tempfile.mkdtemp(), 'asks.jsonl')

    def poll(self, topics, since):
        return []

    def stream(self, topics, since, deadline, clock=None):
        rows, self.rows = self.rows, []
        return iter(rows)

    def decode_answer(self, m):
        return m, m.get('id') in self.authenticated

    def publish(self, topic, message='', **kw):
        self.calls.append(dict(topic=topic, message=message, **kw))
        return dict(id='Q%d' % len(self.calls), time=ASKED, sequence_id=kw.get('sequence_id'))

    def _request(self, method, url, data=None, headers=None, timeout=None):
        self.deleted.append((method, url))
        return contextlib.nullcontext(io.BytesIO(b'{}'))

    def _safe(self, text):
        return str(text)


def button(key, rid='R', mid='B1', keyed=True):
    """The body a tapped button POSTs. On an encrypted topic (from 0.7.1) ask() keys every button with the topic key."""
    if keyed:
        key = n.answer_key(n.derive_topic_key('pw', FakeClient.server, 't'), rid, key)
    return dict(event='message', id=mid, topic='t-answers', time=ASKED + 2, message=f'reply:{rid}:{key}')


def reply(text, rid='R', mid='W1'):
    return dict(event='message', id=mid, topic='t', time=ASKED + 3, message=text, tags=['re-' + rid])


class Clock:
    """Fake monotonic clock: each read moves 1 s, so a deadline passes without sleeping."""
    def __init__(self):
        self.t = 0.0

    def __call__(self):
        self.t += 1.0
        return self.t


def run_permission(client, event=EVENT, trust_plain=False, timeout=600, **kw):
    with patch.object(n, 'new_request_id', return_value='R'), \
            patch.object(n.secrets, 'token_hex', return_value='a' * 32), \
            patch.object(n, '_detached_withdraw'), patch.object(n.signal, 'signal'):
        return n.hook_permission(dict(event), client, 't', timeout=timeout, trust_plain=trust_plain,
                                   env={'HOME': tempfile.mkdtemp()}, clock=Clock(), **kw)


class DecisionMapping(unittest.TestCase):
    def d(self, answer, encrypted=True, trust_plain=False):
        return n.permission_decision(answer, APPROVE, DENY, encrypted, trust_plain)

    def test_only_the_exact_approve_key_allows(self):
        self.assertEqual(self.d(dict(kind='button', answer=APPROVE, authenticated=True))['hookSpecificOutput'],
                         {'hookEventName': 'PermissionRequest', 'decision': {'behavior': 'allow'}})
        self.assertIsNone(self.d(dict(kind='button', answer=APPROVE, authenticated=False)))
        self.assertIsNone(self.d(dict(kind='button', answer=APPROVE)))
        for other in ('approve', APPROVE[:-1] + 'b', APPROVE.upper(), DENY + 'x', ''):
            self.assertIsNone(self.d(dict(kind='button', answer=other, authenticated=True)), other)

    def test_deny_key_denies_and_says_so(self):
        out = self.d(dict(kind='button', answer=DENY))['hookSpecificOutput']['decision']
        self.assertEqual(out['behavior'], 'deny')
        self.assertIn('phone', out['message'])

    def test_plain_topic_never_approves_without_opt_in(self):
        self.assertIsNone(self.d(dict(kind='button', answer=APPROVE), encrypted=False))
        self.assertEqual(self.d(dict(kind='button', answer=APPROVE), encrypted=False, trust_plain=True)
                         ['hookSpecificOutput']['decision']['behavior'], 'allow')
        self.assertEqual(self.d(dict(kind='button', answer=DENY), encrypted=False)
                         ['hookSpecificOutput']['decision']['behavior'], 'deny')

    def test_a_reply_denies_and_passes_its_reason_only_when_trusted(self):
        authed = dict(kind='reply', answer='use staging', reply_to='R', authenticated=True)
        self.assertIn('They wrote: use staging', self.d(authed)['hookSpecificOutput']['decision']['message'])
        # Encrypted topic, reply that did not decrypt to this question: ignored entirely.
        self.assertIsNone(self.d(dict(authed, authenticated=False)))
        # Plain topic: denies, but anyone could have written the text, so it stays out of Claude's context.
        plain = self.d(dict(authed, authenticated=False), encrypted=False)['hookSpecificOutput']['decision']
        self.assertEqual(plain['behavior'], 'deny')
        self.assertNotIn('staging', plain['message'])
        self.assertIn('staging', self.d(dict(authed, authenticated=False), encrypted=False, trust_plain=True)
                      ['hookSpecificOutput']['decision']['message'])

    def test_no_answer_and_non_answers_decide_nothing(self):
        for a in (None, {}, dict(kind='dismissed'), dict(kind='withdrawn'), dict(kind='structured', answer=APPROVE),
                  dict(kind='reply', answer='yes'), dict(kind='reply', answer='ok', reply_to=None)):
            self.assertIsNone(self.d(a), a)


class PermissionFlow(unittest.TestCase):
    def test_encrypted_approve_allows_acks_and_keeps_lock_screen_buttons(self):
        c = FakeClient([button(APPROVE)])
        out = run_permission(c)
        self.assertEqual(out['hookSpecificOutput']['decision'], {'behavior': 'allow'})
        q = c.calls[0]
        self.assertEqual([a['label'] for a in q['actions']], ['Approve', 'Deny'])
        self.assertEqual(q['actions'][0]['body'], button(APPROVE)['message'])
        self.assertTrue(any(t.startswith('exp-') for t in q['tags']), q['tags'])
        self.assertIn('rm -rf build && make', q['message'])
        self.assertEqual(q['title'], 'shop: Run a command')
        # On the Lock Screen iOS shows the agent name, not the title: the project must be in the name.
        self.assertIn('@Claude Code - shop', q['tags'])
        self.assertIn(n.ACK_TAG, c.calls[1]['tags'])  # the phone shows a receipt, not a live button
        self.assertEqual(c.deleted, [])

    def test_encrypted_deny_denies(self):
        out = run_permission(FakeClient([button(DENY)]))
        self.assertEqual(out['hookSpecificOutput']['decision']['behavior'], 'deny')

    def test_authenticated_reply_denies_with_reason(self):
        out = run_permission(FakeClient([reply('not on main')], authenticated={'W1'}))
        self.assertIn('not on main', out['hookSpecificOutput']['decision']['message'])

    def test_replayed_or_foreign_answers_are_ignored_then_withdrawn(self):
        # Another question's answer (old request id, a key from elsewhere), an untagged compose-sheet reply, and a
        # bare 'approve' from the plain-text recipe: none decides, the deadline passes, the question is withdrawn.
        rows = [button(APPROVE, rid='OLD', mid='X1'), button('approve', mid='X2', keyed=False), button(APPROVE[:-1] + 'b', mid='X3'),
                dict(event='message', id='X4', topic='t', time=ASKED + 1, message='go ahead'),
                reply('deny it', rid='OLD', mid='X5')]
        c = FakeClient(rows, authenticated={'X4', 'X5'})
        self.assertIsNone(run_permission(c, timeout=60))
        self.assertEqual(c.deleted, [('DELETE', 'https://ntf-ai.app/t/R')])

    def test_answers_that_decide_nothing_do_not_end_the_wait(self):
        # Someone who knows the topic but not the keys posts a forged reply and a wrong key first. Neither decides,
        # and neither may take the question off the phone: the person's real Approve after them still counts.
        c = FakeClient([reply('stop', mid='U1'), button(APPROVE[:-1] + 'b', mid='U2'), button(APPROVE, mid='B9')])
        out = run_permission(c)
        self.assertEqual(out['hookSpecificOutput']['decision'], {'behavior': 'allow'})
        self.assertEqual(c.deleted, [])
        self.assertEqual(len([q for q in c.calls if n.ACK_TAG in (q.get('tags') or [])]), 1)

    def test_plain_topic_offers_only_deny(self):
        c = FakeClient([button(APPROVE, keyed=False)], encrypted=False)
        self.assertIsNone(run_permission(c, timeout=60))
        self.assertEqual([a['label'] for a in c.calls[0]['actions']], ['Deny'])
        self.assertIn('encrypted topic', c.calls[0]['message'])

    def test_deadline_never_decides_and_withdraws(self):
        c = FakeClient([])
        self.assertIsNone(run_permission(c, timeout=60))
        self.assertEqual(c.deleted, [('DELETE', 'https://ntf-ai.app/t/R')])

    def test_terminal_answer_in_the_transcript_withdraws(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, 'S.jsonl')
            inp = EVENT['tool_input']
            # History: the same command asked and answered before. Its result must not count as this answer.
            rows = [dict(type='assistant', message=dict(content=[dict(type='tool_use', id='old', name='Bash', input=inp)])),
                    dict(type='user', message=dict(content=[dict(type='tool_result', tool_use_id='old')]))]
            Path(path).write_text(''.join(json.dumps(r) + '\n' for r in rows))
            event = dict(EVENT, transcript_path=path)
            watch = n.TranscriptWatch(event)
            self.assertFalse(watch.check())
            with open(path, 'a') as f:
                f.write(json.dumps(dict(type='assistant', message=dict(content=[dict(type='tool_use', id='new', name='Bash', input=inp)]))) + '\n')
            self.assertFalse(watch.check())
            with open(path, 'a') as f:
                f.write(json.dumps(dict(type='user', message=dict(content=[dict(type='tool_result', tool_use_id='new', is_error=True)]))) + '\n')
            self.assertTrue(watch.check())

    def test_terminal_answer_cancels_the_ask_and_withdraws(self):
        c = FakeClient([])
        cancel = threading.Event()
        terminal = []
        with patch.object(n.TranscriptWatch, 'check', return_value=True):
            out = run_permission(c, cancel=cancel, on_terminal=lambda: terminal.append(1), timeout=3600)
        self.assertIsNone(out)
        self.assertEqual(terminal, [1])
        self.assertEqual(c.deleted, [('DELETE', 'https://ntf-ai.app/t/R')])


class HookCommand(unittest.TestCase):
    def run_hook(self, stdin, env_extra=None, argv=('hook', 'claude')):
        home = tempfile.mkdtemp()
        env = {'HOME': home, 'XDG_CONFIG_HOME': os.path.join(home, 'cfg'), 'XDG_CACHE_HOME': os.path.join(home, 'cache')}
        env.update(env_extra or {})
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stderr(err):
            code = n.main(list(argv), stdin=io.StringIO(stdin), stdout=out, env=env)
        log = Path(env['XDG_CACHE_HOME'], 'ntf-ai', 'hook.log')
        return code, out.getvalue(), log.read_text() if log.exists() else ''

    def test_errors_print_nothing_and_exit_zero(self):
        ev = json.dumps(EVENT)
        cases = [('not json', {}), (ev, {}),  # no topic
                 (ev, {'NTF_TOPIC': 'agent-x', 'NTF_SERVER': 'http://127.0.0.1:9'}),  # server down
                 (json.dumps(dict(EVENT, hook_event_name='PreToolUse')), {'NTF_TOPIC': 'agent-x'})]
        for stdin, env in cases:
            code, out, log = self.run_hook(stdin, env)
            self.assertEqual((code, out), (0, ''), stdin[:30])
        self.assertIn('PermissionRequest', self.run_hook(ev, cases[2][1])[2])

    def test_idle_ping_names_the_project(self):
        sent = []
        with patch.object(n.Client, 'publish', lambda self, topic, message='', **kw: sent.append((message, kw)) or {}):
            code, out, _ = self.run_hook(json.dumps(dict(hook_event_name='Notification', notification_type='idle_prompt',
                                                         cwd='/w/shop', message='Claude is waiting for your input')),
                                         {'NTF_TOPIC': 'agent-x'})
            self.assertEqual((code, out), (0, ''))
            self.assertEqual(sent[0][1]['title'], 'shop: waiting for you')
            self.assertIn('@Claude Code - shop', sent[0][1]['tags'])
            # permission_prompt is the approval hook's job, and Stop is off unless asked for.
            for ev in (dict(hook_event_name='Notification', notification_type='permission_prompt'),
                       dict(hook_event_name='Stop')):
                self.run_hook(json.dumps(ev), {'NTF_TOPIC': 'agent-x'})
            self.assertEqual(len(sent), 1)
            self.run_hook(json.dumps(dict(hook_event_name='Stop', cwd='/w/shop')), {'NTF_TOPIC': 'agent-x'},
                          argv=('hook', 'claude', '--on-stop'))
            self.assertEqual(len(sent), 2)

    def test_claudes_own_question_is_a_message_not_an_approval(self):
        # Claude Code 2.1.337 raises PermissionRequest for AskUserQuestion; approving it would answer nothing.
        sent = []
        ev = dict(EVENT, tool_name='AskUserQuestion', tool_input=dict(questions=[dict(
            question='Which colour?', options=[dict(label='Red'), dict(label='Blue')])]))
        with patch.object(n.Client, 'publish', lambda self, topic, message='', **kw: sent.append((message, kw)) or {}):
            code, out, _ = self.run_hook(json.dumps(ev), {'NTF_TOPIC': 'agent-x'})
        self.assertEqual((code, out), (0, ''))
        self.assertEqual(len(sent), 1)
        self.assertEqual(sent[0][1]['title'], 'shop: Claude asks you')
        self.assertIn('Options: Red, Blue', sent[0][0])
        self.assertFalse(sent[0][1].get('actions'))

    def test_default_keeps_the_question_an_hour(self):
        self.assertEqual(n.HOOK_TIMEOUT, 3600)

    def test_sigterm_withdraw_runs_detached_with_settings_in_env(self):
        with patch.object(n.subprocess, 'Popen') as popen:
            n._detached_withdraw('https://ntf-ai.app', 'agent-x', 'R', {'HOME': '/h', 'NTF_TOKEN': 'tk'})
        cmd, kw = popen.call_args[0][0], popen.call_args[1]
        self.assertEqual(cmd[2:6], ['hook', 'claude', '--withdraw', 'R'])
        self.assertNotIn('agent-x', ' '.join(cmd))  # the topic is a secret address; not in ps output
        self.assertEqual((kw['env']['NTF_TOPIC'], kw['env']['NTF_TOKEN']), ('agent-x', 'tk'))
        self.assertTrue(kw.get('start_new_session') or kw.get('creationflags'))


class SenderName(unittest.TestCase):
    """NTF-AI shows an @name message as a message from that agent; on the Lock Screen iOS shows the name and not the
    title (Test iPhone, NTF-AI 1.31, 2026-12-05). The name carries the project, and it must always be a valid name:
    an invalid one would make the hook fail, silently, on every prompt in that folder."""
    def test_names_the_project_and_subagent_and_is_always_valid(self):
        cases = {'/w/shop': 'Claude Code - shop',
                 'C:\\Users\\me\\app\\': 'Claude Code - app',
                 '/x/Mein Projekt (\u00fc) 2026': 'Claude Code - Mein Projekt 2026',
                 '/': 'Claude Code', '': 'Claude Code',
                 '/w/a-very-long-project-folder-name': 'Claude Code - a-very-long-projec'}
        for cwd, want in cases.items():
            self.assertEqual(n.hook_sender(dict(cwd=cwd)), want)
        self.assertEqual(n.hook_sender(dict(cwd='/w/shop', agent_type='Explore')), 'Claude Code - shop - Explore')
        self.assertEqual(n.hook_sender(dict(cwd='/w/shop'), 'Build bot'), 'Build bot - shop')
        for cwd in ('/\u4e2d\u6587', '/w/' + '-' * 40, '/w/..', '/w/ntfy-ios-NextGen'):
            for agent in (None, 'general-purpose', '\U0001F600'):
                name = n.hook_sender(dict(cwd=cwd, agent_type=agent))
                self.assertEqual(n.agent_tags([], name)[0], '@' + name)  # raises if invalid

    def test_claudes_own_question_names_the_project_too(self):
        c = FakeClient()
        n.claude_ping(dict(EVENT, tool_name='AskUserQuestion', tool_input=dict(questions=[dict(question='Which?')])),
                      c, 't')
        self.assertIn('@Claude Code - shop', c.calls[0]['tags'])


class QuestionSize(unittest.TestCase):
    def test_worst_case_question_fits_an_encrypted_message(self):
        c = n.Client('https://ntf-ai.app')
        c.topic_password = 'pw'
        topic = 'agent-' + 'f' * 50
        for text in ('x' * 50000, '\u00e9' * 30000, '\U0001F600' * 20000):
            for name, inp in (('Bash', dict(command=text, description=text)),
                              ('Edit', dict(file_path='/a/' + 'p' * 200, old_string=text, new_string=text)),
                              ('mcp__srv__tool', dict(q=text))):
                title, body = n.permission_question(dict(EVENT, tool_name=name, tool_input=inp,
                                                         agent_type='general-purpose'), True)
                actions = n.question_actions(n.topic_url(c.server, topic + '-answers'), 'f' * 16,
                                             [('Approve', APPROVE), ('Deny', DENY)])
                body_ = dict(topic=topic, message=body, title=title, tags=['@' + 'n' * 32, 'agent', 'exp-1800000000'],
                             actions=actions, sequence_id='f' * 16)
                size = len(json.dumps(c.encode_publish(body_)).encode())
                self.assertLess(size, 4096, (name, size))
                self.assertIn('more characters cut', body)


class Install(unittest.TestCase):
    OTHER = {'type': 'command', 'command': 'notify-me.sh', 'timeout': 5}
    PROGRAM = ['/usr/local/bin/ntf']

    def settings(self):
        return {'model': 'opus', 'permissions': {'allow': ['Bash(ls)']},
                'hooks': {'PermissionRequest': [{'matcher': 'Bash', 'hooks': [self.OTHER]}],
                          'Notification': [{'hooks': [self.OTHER]}],
                          'PreToolUse': [{'matcher': '*', 'hooks': [self.OTHER]}]}}

    def entries(self, timeout=3600, on_stop=False):
        return n.hook_entries(n.hook_command(self.PROGRAM, timeout), timeout, on_stop)

    def test_merge_adds_ours_after_others_and_is_idempotent(self):
        new, changes = n.merge_hooks(self.settings(), self.entries())
        self.assertEqual(changes, [('PermissionRequest', 'added'), ('Notification', 'added')])
        self.assertEqual(new['hooks']['PermissionRequest'][0], {'matcher': 'Bash', 'hooks': [self.OTHER]})
        self.assertEqual(new['hooks']['PermissionRequest'][1]['hooks'][0]['command'], '/usr/local/bin/ntf hook claude --timeout 3600')
        self.assertEqual(new['hooks']['Notification'][1]['matcher'], 'idle_prompt')
        self.assertEqual((new['model'], new['permissions'], new['hooks']['PreToolUse']),
                         ('opus', {'allow': ['Bash(ls)']}, [{'matcher': '*', 'hooks': [self.OTHER]}]))
        again, changes = n.merge_hooks(new, self.entries())
        self.assertEqual((again, changes), (new, []))

    def test_reinstall_updates_in_place_and_remove_keeps_others(self):
        first, _ = n.merge_hooks(self.settings(), self.entries())
        second, changes = n.merge_hooks(first, self.entries(timeout=900, on_stop=True))
        self.assertEqual(changes, [('PermissionRequest', 'updated'), ('Notification', 'updated'), ('Stop', 'added')])
        self.assertEqual(len(second['hooks']['PermissionRequest']), 2)
        self.assertEqual(second['hooks']['PermissionRequest'][1]['hooks'][0]['timeout'], 900)
        removed, changes = n.merge_hooks(second, None)
        self.assertEqual(sorted(changes), [('Notification', 'removed'), ('PermissionRequest', 'removed'), ('Stop', 'removed')])
        self.assertEqual(removed, self.settings())

    def test_ours_is_recognised_however_it_is_spelled(self):
        for cmd in ('ntf hook claude', "'/opt/x y/bin/ntf-ai' hook claude --timeout 60",
                    "/usr/bin/python3 '/w/ntf_ai.py' hook claude", r'C:\Users\me\ntf.exe hook claude'):
            self.assertTrue(n.is_ntf_hook(cmd), cmd)
        for cmd in ('notify-me.sh', 'ntf send hook claude', 'my-ntf hook claude', 'ntf hook claude && echo done', None):
            self.assertFalse(n.is_ntf_hook(cmd), cmd)

    def test_install_file_asks_writes_and_removes(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, 'settings.json')
            Path(path).write_text(json.dumps(self.settings(), indent=2) + '\n')
            os.chmod(path, 0o640)
            env = {'HOME': tmp, 'XDG_CONFIG_HOME': os.path.join(tmp, 'cfg'), 'NTF_TOPIC': 'agent-x'}

            def run(*argv):
                out = io.StringIO()
                with patch.object(n, 'ntf_program', return_value=self.PROGRAM):
                    code = n.main(['hook', *argv, 'claude', '--settings', path], stdin=io.StringIO(''), stdout=out, env=env)
                return code, out.getvalue()

            code, out = run('install')  # not a terminal and no --yes: shows the plan, changes nothing
            self.assertEqual(code, n.EXIT_USAGE)
            self.assertIn('deny but not approve', out)
            self.assertEqual(json.loads(Path(path).read_text()), self.settings())
            code, out = run('install', '--yes')
            self.assertEqual(code, 0)
            data = json.loads(Path(path).read_text())
            self.assertEqual(data['hooks']['PermissionRequest'][1]['hooks'][0]['timeout'], n.HOOK_TIMEOUT)
            self.assertEqual(os.stat(path).st_mode & 0o777, 0o640)
            self.assertIn('Nothing to change', run('install', '--yes')[1])
            env['NTF_TOPIC_PASSWORD'] = 'pw'
            self.assertIn('encrypted', run('install', '--dry-run')[1])
            run('remove', '--yes')
            self.assertEqual(json.loads(Path(path).read_text()), self.settings())

    def test_project_install_writes_the_uncommitted_local_file_and_warns_if_git_would_track_it(self):
        # The hook line names the topic; on a plain topic that is enough to read the Approve key. So --project writes
        # .claude/settings.local.json, never the shared settings.json, and says so when git would still commit it.
        with tempfile.TemporaryDirectory() as tmp:
            env = {'HOME': tmp, 'XDG_CONFIG_HOME': os.path.join(tmp, 'cfg'), 'NTF_TOPIC': 'agent-x'}
            here = os.getcwd()
            os.chdir(tmp)
            try:
                for tracked in (True, False):
                    out = io.StringIO()
                    with patch.object(n, 'ntf_program', return_value=self.PROGRAM), \
                            patch.object(n, 'git_ignored', return_value=not tracked):
                        code = n.main(['hook', 'install', 'claude', '--project', '--yes'], stdin=io.StringIO(''),
                                      stdout=out, env=env)
                    self.assertEqual(code, 0)
                    self.assertEqual('add .claude/settings.local.json to .gitignore' in out.getvalue(), tracked)
            finally:
                os.chdir(here)
            self.assertTrue(os.path.exists(os.path.join(tmp, '.claude', 'settings.local.json')))
            self.assertFalse(os.path.exists(os.path.join(tmp, '.claude', 'settings.json')))

    def test_broken_settings_are_refused(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, 'settings.json')
            Path(path).write_text('{"hooks": ')
            err = io.StringIO()
            with contextlib.redirect_stderr(err):
                self.assertEqual(n.main(['hook', 'install', 'claude', '--settings', path, '--yes'], stdout=io.StringIO(),
                                        env={'HOME': tmp}), n.EXIT_USAGE)
                self.assertEqual(n.main(['hook', 'install', 'codex', '--settings', path, '--yes'],
                                        stdout=io.StringIO(), env={'HOME': tmp}),
                                 n.EXIT_USAGE)
            self.assertEqual(Path(path).read_text(), '{"hooks": ')
            self.assertIn('fix it first', err.getvalue())


class CodexHook(unittest.TestCase):
    def test_authenticated_decisions_and_terminal_handoff(self):
        for answer, expected in [(APPROVE, 'allow'), (DENY, 'deny'), ('terminal', None)]:
            with self.subTest(answer=answer):
                client = FakeClient([button(APPROVE, keyed=False, mid='guess'), button(answer)])
                decision = run_permission(client, codex=True)
                if expected:
                    self.assertEqual(decision['hookSpecificOutput']['decision']['behavior'], expected)
                else:
                    self.assertIsNone(decision)
                self.assertEqual(bool(client.deleted), expected is None)
                question = client.calls[0]
                self.assertIn('@Codex - shop', question['tags'])
                self.assertEqual([a['label'] for a in question['actions']], ['Approve', 'Deny', 'Answer in terminal'])
        plain = FakeClient([button(APPROVE, keyed=False)], encrypted=False)
        self.assertIsNone(run_permission(plain, codex=True, trust_plain=True, timeout=5))
        self.assertEqual([a['label'] for a in plain.calls[0]['actions']], ['Deny', 'Answer in terminal'])
        self.assertTrue(plain.deleted)

    def test_windows_codex_command_quotes_the_executable_and_settings(self):
        with patch.object(n.os, 'name', 'nt'):
            cmd = n.hook_command([r"C:\My Tools\ntf.exe"], 300, agent="codex", extra=["--as", "Sam's bot"])
        self.assertEqual(cmd, r"& 'C:\My Tools\ntf.exe' 'hook' 'codex' '--timeout' '300' '--as' 'Sam''s bot'")
        self.assertTrue(n.is_ntf_hook(cmd, 'codex'))

    def test_large_quoted_patch_fits_with_all_three_keyed_actions(self):
        client = n.Client(FakeClient.server)
        client.topic_password = 'pw'
        topic = 't' * 56
        patch_text = '*** Begin Patch\n' + ('+"path": "a\\b"\n' * 500)
        event = dict(EVENT, tool_name='apply_patch', tool_input={'command': patch_text})
        title, message = n.permission_question(event, True, codex=True)
        actions = n.question_actions(n.topic_url(client.server, topic + '-answers'), 'a' * 16,
                                     [('Approve', APPROVE), ('Deny', DENY), ('Answer in terminal', 'terminal')],
                                     key=n.answer_mac_key(client, topic))
        encoded = client.encode_publish(dict(topic=topic, title=title, message=message, actions=actions,
                                             tags=['@' + 'n' * 32, 'agent', 'exp-1800000000']))
        self.assertLess(len(encoded['message']), 4096)
        self.assertIn('characters cut', message)

    def test_install_update_and_remove_preserve_codex_configuration(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            path = root / 'hooks.json'
            config = root / 'config.toml'
            config.write_text('model = "example"\n')
            other = {'hooks': [{'type': 'command', 'command': 'printf ntf hook codex'}]}
            existing = {'description': 'my hooks', 'hooks': {
                'PermissionRequest': [other], 'PreToolUse': [{'matcher': 'Bash', 'hooks': [Install.OTHER]}]}}
            path.write_text(json.dumps(existing))
            env = {'HOME': tmp, 'CODEX_HOME': tmp, 'NTF_TOPIC': 'test', 'NTF_TOPIC_PASSWORD': 'pw'}
            def run(action, *flags):
                return n.main(['hook', action, 'codex', *flags], stdin=io.StringIO(), stdout=io.StringIO(), env=env)
            self.assertEqual(run('install'), n.EXIT_USAGE)
            self.assertEqual(json.loads(path.read_text()), existing)
            self.assertEqual(run('install', '--yes'), 0)
            original = path.read_bytes()
            groups = json.loads(original)['hooks']['PermissionRequest']
            self.assertEqual(groups[0], other)
            hook = groups[1]['hooks'][0]
            self.assertIn('hook codex --timeout 300', hook['command'])
            self.assertIn('--password-env NTF_TOPIC_PASSWORD', hook['command'])
            self.assertGreater(hook['timeout'], 300)
            self.assertEqual(run('install', '--yes'), 0)
            self.assertEqual(path.read_bytes(), original)
            self.assertEqual(run('install', '--timeout', '15', '--yes'), 0)
            self.assertIn('hook codex --timeout 15', path.read_text())
            self.assertEqual(run('remove', '--yes'), 0)
            self.assertEqual(json.loads(path.read_text()), existing)
            self.assertEqual(config.read_text(), 'model = "example"\n')


class Version(unittest.TestCase):
    def test_version(self):
        self.assertEqual(n.VERSION, '0.7.2')


if __name__ == '__main__':
    unittest.main()
