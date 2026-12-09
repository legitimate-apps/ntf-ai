# SPDX-License-Identifier: MIT
"""ntf 0.7.1: on an encrypted topic, a button answer counts only with its question's secret key.

The buttons are ntfy http actions, so the Lock Screen can send them, but they POST in plaintext to `<topic>-answers`.
Before 0.7.1 the body was `reply:<request id>:<answer>`, and the request id is the question's outer sequence id: anyone
who knew the topic name could post `reply:<id>:approve` and `ntf ask` returned "approve" (measured 2026-12-09 on
ntf-ai.app). From 0.7.1 each button's body carries a key derived from the topic password and the question, which only
exists inside the ciphertext. A guessed body decides nothing and does not end the wait; the keyed body maps back to
the caller's answer. Plain topics are unchanged: there the topic name is the password.
"""
import os
from pathlib import Path
import sys
import tempfile
import unittest
sys.path.insert(0, os.environ.get('NTF_CLI_DIR', str(Path(__file__).resolve().parents[1])))
import ntf_ai as n

ASKED = 1000


class FakeClient:
    """Enough of ntf_ai.Client for ask() and question_status(). `script(client)` returns the rows the stream (or
    status poll) sees, so a test can build the person's real tap from the question that was published."""
    server = 'https://ntf-ai.app'

    def __init__(self, script, encrypted=True):
        self.script, self.calls = script, []
        self.topic_password = 'correct horse' if encrypted else None
        self.e2e_strict = False
        self.ledger_file = os.path.join(tempfile.mkdtemp(), 'asks.jsonl')
        self.streamed = False

    def poll(self, topics, since):
        return self.script(self) if self.streamed else []

    def stream(self, topics, since, deadline, clock=None):
        if self.streamed:
            return iter([])
        self.streamed = True
        return iter(self.script(self))

    def decode_answer(self, m):
        return m, False  # every row here is plaintext, as an http action's POST is

    def publish(self, topic, message='', **kw):
        self.calls.append(dict(topic=topic, message=message, **kw))
        return dict(id='Q%d' % len(self.calls), time=ASKED, sequence_id=kw.get('sequence_id'))

    def capabilities(self):
        return {}


def post(body, mid):
    return dict(event='message', id=mid, topic='t-answers', time=ASKED + 2, message=body)


def tap(client, label, mid='TAP'):
    """The person's tap: exactly the body of the button the question carried."""
    action = next(a for a in client.calls[0]['actions'] if a.get('label') == label)
    return post(action['body'], mid)


def clock():
    t = [0.0]

    def tick():
        t[0] += 1.0
        return t[0]
    return tick


def ask(client, **kw):
    return n.ask(client, 't', 'Deploy?', request_id='R', accept_reply=False, ack=False, settle=False, timeout=30,
                 clock=clock(), wall_clock=lambda: ASKED, **kw)


class KeyedAnswers(unittest.TestCase):
    def test_forged_button_answer_on_encrypted_topic_does_not_approve(self):
        # Red on 0.7.0: status "answered", answer "approve", authenticated false.
        c = FakeClient(lambda c: [post('reply:R:approve', 'FORGED')])
        res = ask(c)
        self.assertEqual(res['status'], 'timeout', res)
        self.assertNotIn('answer', res)

    def test_forgery_does_not_end_the_wait_and_the_keyed_tap_answers(self):
        c = FakeClient(lambda c: [post('reply:R:approve', 'F1'), post('reply:R:approve~' + '0' * 32, 'F2'),
                                  tap(c, 'Approve')])
        res = ask(c)
        self.assertEqual((res['status'], res['answer'], res['kind'], res['authenticated'], res['message_id']),
                         ('answered', 'approve', 'button', True, 'TAP'))
        # The key never appears outside the ciphertext: the published actions are what gets encrypted.
        self.assertNotIn('reply:R:approve', [a['body'] for a in c.calls[0]['actions']])

    def test_keyed_reject_still_rejects(self):
        c = FakeClient(lambda c: [tap(c, 'No')])
        res = ask(c, buttons=[('Yes', 'yes'), ('No', 'no')], reject_answers=['no'])
        self.assertEqual((res['status'], res['answer']), ('rejected', 'no'))

    def test_a_key_from_another_question_or_password_does_not_count(self):
        other = n.answer_key(n.derive_topic_key('correct horse', 'https://ntf-ai.app', 't'), 'OLD', 'approve')
        wrong = n.answer_key(n.derive_topic_key('guess', 'https://ntf-ai.app', 't'), 'R', 'approve')
        c = FakeClient(lambda c: [post('reply:R:' + other, 'X1'), post('reply:R:' + wrong, 'X2')])
        self.assertEqual(ask(c)['status'], 'timeout')

    def test_non_ascii_forgery_is_ignored_not_a_crash(self):
        # hmac.compare_digest raises TypeError on non-ASCII str: a posted body must never end the wait that way.
        c = FakeClient(lambda c: [post('reply:R:\u00e9~x', 'U1'), post('reply:R:approve~\u00e9' + '0' * 31, 'U2'),
                                  post('reply:R:\ud800~' + '0' * 32, 'U3'), tap(c, 'Approve')])
        res = ask(c)
        self.assertEqual((res['status'], res['answer'], res['message_id']), ('answered', 'approve', 'TAP'))

    def test_status_reads_the_keyed_answer_and_ignores_the_forgery(self):
        # --no-wait then `ntf status`, in another process with no ledger: the key is derived, not stored.
        c = FakeClient(lambda c: [post('reply:R:approve', 'F1'), tap(c, 'Reject')])
        self.assertEqual(ask(c, wait=False)['status'], 'pending')
        c.streamed, c.ledger_file = True, os.path.join(tempfile.mkdtemp(), 'asks.jsonl')
        out = n.question_status(c, 't', 'R', now=ASKED + 5)
        self.assertEqual((out['state'], out['answer']['answer'], out['answer']['authenticated']),
                         ('answered', 'reject', True))

    def test_forged_written_reply_never_ends_a_no_reply_wait(self):
        # `ntf ask --no-reply ... && cmd`: a reply tagged for this question, signed or not, on either topic kind,
        # keeps the wait going to the deadline (status timeout, exit 4).
        for encrypted in (True, False):
            forged = dict(event='message', id='W', topic='t', time=ASKED + 2, message='approve', tags=['re-R'])
            res = ask(FakeClient(lambda c: [forged], encrypted=encrypted))
            self.assertEqual(res['status'], 'timeout', (encrypted, res))

    def test_json_exits_7_on_an_unauthenticated_answer(self):
        # Red on 0.7.0 (exit 0): `ntf ask --json ... && cmd` must not run on an answer anyone could have sent.
        import contextlib, io, json
        from unittest.mock import patch
        res = dict(status='answered', kind='reply', answer='approve', valid=None, request_id='R', authenticated=False)
        out, err = io.StringIO(), io.StringIO()
        with patch.object(n, 'ask', return_value=res), patch.object(n, 'load_config', return_value={}), \
                contextlib.redirect_stderr(err):
            code = n.main(['ask', '--json', 'Q'], stdout=out, env={'NTF_TOPIC': 't', 'NTF_TOPIC_PASSWORD': 'pw'})
        self.assertEqual((code, json.loads(out.getvalue())['authenticated']), (7, False))

    def test_plain_topic_is_unchanged(self):
        c = FakeClient(lambda c: [post('reply:R:approve', 'P1')], encrypted=False)
        res = ask(c)
        self.assertEqual((res['status'], res['answer'], res['authenticated']), ('answered', 'approve', False))
        self.assertEqual(c.calls[0]['actions'][0]['body'], 'reply:R:approve')


if __name__ == '__main__':
    unittest.main()
