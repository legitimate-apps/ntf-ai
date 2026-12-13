# SPDX-License-Identifier: MIT
"""ntf 0.9.0: devices confirm that a question or message arrived (notif 1.42).

`ntf ask` tags its question `rcpt`; each device answers once on <topic>-answers with delivered:<request id>:<mark>.
These tests pin that a confirmation is counted once per device, is never an answer, never reaches a reader of the
topic, and that silence is only reported where a device has confirmed before.
"""
import contextlib
import io
import json
import os
from pathlib import Path
import sys
import tempfile
import time
import unittest
from unittest.mock import patch
sys.path.insert(0, os.environ.get('NTF_CLI_DIR', str(Path(__file__).resolve().parents[1])))
import ntf_ai as n

ASKED = int(time.time())  # the ledger drops questions older than 30 days


def delivered(request_id='R', mark='0123abcd', after=2, id=None):
    return dict(id=id or 'D' + mark + str(after), event='message', topic='t-answers', time=ASKED + after, priority=1,
                tags=['agent', 'dlv', 're-' + request_id], message=f'delivered:{request_id}:{mark}')


def tapped():
    return dict(id='A1', event='message', topic='t-answers', time=ASKED + 9, message='reply:R:approve')


class Server(n.Client):
    """The client with its network replaced: records publishes and replays the events a test gives it."""

    def __init__(self, events=(), password=None, ledger=None):
        super().__init__('https://ntf-ai.app')
        self.events, self.sent, self.clock = list(events), [], [0.0]
        self.topic_password = password
        self.ledger_file = ledger or os.path.join(tempfile.mkdtemp(), 'asks.jsonl')

    def poll(self, topics, since):
        return [m for m in self.events if m['topic'] in topics] if len(topics) > 1 or since != 'all' else []

    def stream(self, topics, since, deadline, clock=None):
        yield from [m for m in self.events if m['topic'] in topics]
        self.clock[0] = max(self.clock[0], deadline)

    def _request(self, method, url, data=None, headers=None, timeout=None):
        body = json.loads(data)
        self.sent.append(body)
        return contextlib.nullcontext(io.BytesIO(json.dumps(
            dict(id='Q1', time=ASKED, event='message', topic=body['topic'], **({'sequence_id': body['sequence_id']}
                 if body.get('sequence_id') else {}))).encode()))

    def ask(self, **kw):
        kw = dict(dict(request_id='R', timeout=300, clock=lambda: self.clock[0]), **kw)
        return n.ask(self, 't', 'Deploy?', **kw)


class AskTests(unittest.TestCase):
    def test_each_device_counts_once_and_the_answer_still_decides(self):
        heard = []
        c = Server([delivered(), delivered(id='again', after=4), delivered(mark='ffffffff', after=5),
                    delivered('other', mark='eeeeeeee'), tapped()])
        res = c.ask(on_delivery=lambda *a: heard.append(a))
        self.assertEqual((res['status'], res['answer'], res['devices'], res['delivered_at']), ('answered', 'approve', 2, ASKED + 2))
        self.assertEqual(heard, [(1, 2)], 'said once, when the first device has it')
        self.assertEqual(c.sent[0]['tags'], ['agent', 'rcpt'])
        self.assertEqual(n.find_ask('R', path=c.ledger_file)['final']['devices'], 2)

    def test_a_confirmation_is_not_an_answer(self):
        c = Server([delivered()])
        res = c.ask()
        self.assertEqual((res['status'], res['devices']), ('timeout', 1))
        self.assertNotIn('answer', res)
        # The settled copy asks for nothing: a device that gets only that never had the question.
        self.assertEqual([m['tags'] for m in c.sent], [['agent', 'rcpt'], ['agent']])

    def test_silence_is_reported_once_and_only_where_a_device_confirmed_before(self):
        heard, c = [], Server()
        self.assertEqual(c.ask(on_delivery=lambda *a: heard.append(a))['devices'], 0)
        self.assertEqual(heard, [], 'an app older than 1.42 never confirms')
        Server([delivered('R0')], ledger=c.ledger_file).ask(request_id='R0')
        c.clock = [0.0]
        c.ask(request_id='R2', on_delivery=lambda *a: heard.append(a))
        self.assertEqual(heard, [(0, n.DELIVERY_LATE)])

    def test_the_request_is_inside_the_encrypted_text(self):
        c = Server([delivered()], password='correct horse')
        res = c.ask(settle=False)
        self.assertEqual(res['devices'], 1)
        self.assertNotIn('rcpt', c.sent[0].get('tags', []))
        inner = json.loads(n.decrypt_jwe(c._topic_key('t'), c.sent[0]['message']))
        self.assertEqual(inner['tags'], ['agent', 'rcpt'])


class StatusTests(unittest.TestCase):
    def test_status_reports_devices_without_changing_the_state(self):
        entry = dict(id='R', topic='t', server='https://ntf-ai.app', asked_at=ASKED, message_id='Q1', buttons=[['Approve', 'approve']])
        question = dict(id='Q1', event='message', topic='t', time=ASKED, sequence_id='R', tags=['agent', 'rcpt'], actions=[{}])
        out = n.fold_status(entry, [question], now=ASKED + 9)
        self.assertEqual((out['state'], out['devices'], 'delivered_at' in out), ('pending', 0, False))
        out = n.fold_status(entry, [question, delivered(), delivered(mark='ffffffff')], now=ASKED + 9)
        self.assertEqual((out['state'], out['devices'], out['delivered_at']), ('pending', 2, ASKED + 2))
        # After the server dropped them, the ledger's count stands.
        out = n.fold_status(dict(entry, final=out), [], now=ASKED + 30 * 86400)
        self.assertEqual((out['devices'], out['delivered_at']), (2, ASKED + 2))


class ApprovalReminderTests(unittest.TestCase):
    def approve(self, server, timeout=3600, **kw):
        event = dict(hook_event_name='PermissionRequest', cwd='/home/me/shop', session_id='S', tool_name='Bash',
                     tool_input=dict(command='make'), transcript_path='/nonexistent/S.jsonl')
        with patch.object(n, 'new_request_id', return_value='R'), patch.object(n, '_detached_withdraw'), \
                patch.object(n, 'withdraw_question'), patch.object(n.signal, 'signal'):
            return n.hook_permission(event, server, 't', timeout=timeout, trust_plain=True,
                                     env={'HOME': tempfile.mkdtemp()}, clock=lambda: server.clock[0], **kw)

    def test_an_unanswered_approval_pings_once_more_with_the_same_buttons(self):
        server = Server()
        self.assertIsNone(self.approve(server))
        first, reminder = server.sent  # one reminder in the whole hour
        self.assertFalse([t for t in first['tags'] if t.startswith('rem-')])
        self.assertEqual(reminder['tags'], first['tags'] + ['rem-1'])
        self.assertEqual({a['action'] for a in reminder['actions']}, {'http'})  # they work from the lock screen
        for key in ('sequence_id', 'title', 'message', 'actions', 'priority'):
            self.assertEqual(reminder.get(key), first.get(key), key)
        events = [dict(m, id=f'Q{i}', event='message', time=ASKED + i) for i, m in enumerate(server.sent)]
        self.assertEqual(n.fold_status(dict(id='R', topic='t', server=server.server, buttons=[]), events)
                         ['reminders_sent'], 1)

    def test_no_reminder_when_little_time_is_left_or_the_terminal_answered(self):
        server = Server()
        self.approve(server, timeout=n.HOOK_REMIND + 60)
        self.assertEqual(len(server.sent), 1)
        server, cancel = Server(), n.threading.Event()
        stream = server.stream

        def answered_at_ten_minutes(*a, **kw):
            yield from stream(*a, **kw)
            if server.clock[0] >= n.HOOK_REMIND:
                cancel.set()
        server.stream = answered_at_ten_minutes
        self.approve(server, cancel=cancel)
        self.assertEqual(len(server.sent), 1)


class CommandTests(unittest.TestCase):
    def run_cli(self, args, events=()):
        made = []

        def client(*a, **kw):
            made.append(Server(events))
            return made[0]
        out, err = io.StringIO(), io.StringIO()
        with patch.object(n, 'Client', client), patch.dict(os.environ, {'XDG_CONFIG_HOME': tempfile.mkdtemp()}), \
                contextlib.redirect_stderr(err):
            code = n.main(args + ['--topic', 't'], stdin=io.StringIO(''), stdout=out)
        return code, out.getvalue(), err.getvalue(), made[0].sent if made else None

    def test_send_confirm(self):
        code, out, err, sent = self.run_cli(['send', '--confirm', 'Build finished'], [delivered('Q1')])
        self.assertEqual((code, out), (0, 'Q1\n'))
        self.assertIn('arrived on 1 device in 2s', err)
        self.assertEqual(sent[0]['message'], 'Build finished')
        self.assertEqual(sent[0]['tags'], ['agent', 'rcpt'])

        code, out, _, _ = self.run_cli(['send', '--confirm', '--json', 'Hi'], [delivered('Q1')])
        self.assertEqual((code, json.loads(out)['devices'], json.loads(out)['delivered_at']), (0, 1, ASKED + 2))

    def test_send_confirm_without_one_exits_4_and_says_it_was_sent(self):
        code, out, err, _ = self.run_cli(['send', '--confirm', '--timeout', '0.2', 'Hi'], [delivered('other')])
        self.assertEqual((code, out), (4, 'Q1\n'))
        self.assertIn('sent, but no device confirmed it', err)

    def test_plain_send_asks_for_nothing(self):
        code, out, _, sent = self.run_cli(['send', 'Hi'])
        self.assertEqual((code, out, sent[0]['tags']), (0, 'Q1\n', ['agent']))

    def test_send_confirm_needs_the_agent_tag(self):
        self.assertEqual(self.run_cli(['send', '--confirm', '--no-agent-tag', 'Hi'])[0], n.EXIT_USAGE)

    def test_readers_never_see_one(self):
        events = [delivered(), tapped()]
        for args in (['read', '--answers', '--json'], ['listen', '--answers', '--json', '--count', '1', '--timeout', '5']):
            with self.subTest(args=args):
                code, out, _, _ = self.run_cli(args, events)
                self.assertEqual((code, [json.loads(l)['id'] for l in out.splitlines()]), (0, ['A1']))


if __name__ == '__main__':
    unittest.main()
