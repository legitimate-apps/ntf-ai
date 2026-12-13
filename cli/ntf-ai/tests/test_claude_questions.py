"""ntf 0.9.0: the phone answers Claude Code's own question (AskUserQuestion) when it is one question with one choice.

Claude Code 2.1.346 takes the answer from a PermissionRequest hook as decision allow + updatedInput {the tool's input,
answers: {question: label or typed text}} (measured 2026-12-13 in a real session, labels and typed text both)."""
import itertools
import json
import tempfile
import unittest
from unittest.mock import patch

from test_release_070 import ASKED, EVENT, Clock, FakeClient, button, n, reply

QUESTION = dict(question='Which colour?', header='Colour', multiSelect=False,
                options=[dict(label='Red', description='Warm'), dict(label='Blue', description='Cool')])
KEYS = ['pick-' + c * 32 for c in 'abcd']


def event(*questions):
    return dict(EVENT, tool_name='AskUserQuestion', tool_input=dict(questions=list(questions or [QUESTION])))


def run(client, ev=None, trust_plain=False, **kw):
    ev = ev or event()
    hexes = itertools.chain(['0' * 32, '1' * 32], (c * 32 for c in 'abcd'))  # approve, deny, then one per option
    with patch.object(n, 'new_request_id', return_value='R'), \
            patch.object(n.secrets, 'token_hex', side_effect=lambda _n: next(hexes)), \
            patch.object(n, '_detached_withdraw'), patch.object(n.signal, 'signal'):
        return n.hook_permission(dict(ev), client, 't', timeout=600, trust_plain=trust_plain,
                                 env={'HOME': tempfile.mkdtemp()}, clock=Clock(), choices=n.claude_choices(ev), **kw)


def answers(decision):
    d = decision['hookSpecificOutput']['decision']
    assert d['behavior'] == 'allow' and d['updatedInput']['questions'] == [QUESTION]
    return d['updatedInput']['answers']


class WhichQuestions(unittest.TestCase):
    def test_one_question_with_one_choice_can_be_answered(self):
        self.assertEqual(n.claude_choices(event()), ('Which colour?', [('Red', 'Warm'), ('Blue', 'Cool')]))

    def test_everything_else_stays_in_the_terminal(self):
        four = [dict(label=x) for x in 'ABCD']
        for q in ([QUESTION, QUESTION], [dict(QUESTION, multiSelect=True)], [dict(QUESTION, options=four + [dict(label='E')])],
                  [dict(QUESTION, options=[dict(label='Only')])], [dict(QUESTION, options=[dict(label='A'), dict(label='A')])],
                  [dict(QUESTION, options=[dict(label='A'), dict(label='x' * 61)])], [dict(QUESTION, question='')],
                  [dict(QUESTION, options='Red')], ['Which?'], []):
            self.assertIsNone(n.claude_choices(dict(EVENT, tool_input=dict(questions=q))), q)
        self.assertIsNone(n.claude_choices(dict(EVENT, tool_input='x')))
        self.assertEqual(len(n.claude_choices(event(dict(QUESTION, options=four)))[1]), 4)


class PhoneAnswers(unittest.TestCase):
    def test_a_tapped_option_becomes_claudes_answer(self):
        c = FakeClient([button(KEYS[1])])
        self.assertEqual(answers(run(c)), {'Which colour?': 'Blue'})
        q = c.calls[0]
        self.assertEqual(q['title'], 'shop: Claude asks you')
        self.assertTrue(q['message'].startswith('Which colour?\n\nRed: Warm\nBlue: Cool\n'))
        self.assertEqual([a['label'] for a in q['actions']], ['Red', 'Blue'])
        self.assertEqual({a['action'] for a in q['actions']}, {'http'})  # they work from the lock screen
        self.assertNotIn('Approve', json.dumps(q))

    def test_a_written_reply_is_the_answer_in_the_persons_words(self):
        c = FakeClient([reply('Neither, make it teal')], authenticated=['W1'])
        self.assertEqual(answers(run(c)), {'Which colour?': 'Neither, make it teal'})

    def test_an_answer_nobody_can_vouch_for_decides_nothing(self):
        # Encrypted topic: a bare key, a guessed key, a reply that didn't decrypt to this question.
        for rows in ([button(KEYS[0], keyed=False)], [button('pick-' + 'e' * 32)], [reply('Blue')],
                     [dict(reply('You received a file: x.png'), attachment=dict(name='x.png'))], []):
            c = FakeClient(rows, authenticated=['W1'] if rows and rows[0].get('attachment') else ())
            self.assertIsNone(run(c), rows)
            self.assertTrue(c.deleted, rows)  # the question leaves the phone; the terminal menu stays
        # Plain topic without the opt-in: never asked this way at all (run_hook), and never decided.
        d = n.question_decision(dict(kind='button', answer=KEYS[0]), event(), {KEYS[0]: 'Red'}, False, False)
        self.assertIsNone(d)

    def test_plain_topic_answers_only_after_the_opt_in(self):
        c = FakeClient([button(KEYS[0], keyed=False)], encrypted=False)
        self.assertEqual(answers(run(c, trust_plain=True)), {'Which colour?': 'Red'})

    def test_four_options_use_the_answer_form(self):
        four = dict(QUESTION, options=[dict(label=x) for x in ('North', 'East', 'South', 'West')])
        c = FakeClient([dict(event='message', id='S1', topic='t', time=ASKED + 2, message=KEYS[3],
                             tags=['re-R', 'ans'])], authenticated=['S1'])
        d = run(c, event(four))['hookSpecificOutput']['decision']
        self.assertEqual(d['updatedInput']['answers'], {'Which colour?': 'West'})


class HookEntry(unittest.TestCase):
    def hook(self, env, argv=('hook', 'claude'), ev=None):
        import io
        out = io.StringIO()
        with patch.object(n, 'hook_permission', return_value=n.decision_output('allow')) as asked, \
                patch.object(n.Client, 'publish', return_value={}) as sent:
            args = n.build_parser().parse_args(list(argv))
            n.run_hook(args, io.StringIO(json.dumps(ev or event())), out, dict(env, HOME=tempfile.mkdtemp()))
        return asked, sent, out.getvalue()

    def test_plain_topic_keeps_the_message_until_the_person_opts_in(self):
        asked, sent, out = self.hook({'NTF_TOPIC': 'agent-x'})
        self.assertEqual((asked.call_count, sent.call_count, out), (0, 1, ''))
        asked, sent, out = self.hook({'NTF_TOPIC': 'agent-x'}, argv=('hook', 'claude', '--allow-unencrypted'))
        self.assertEqual((asked.call_count, sent.call_count), (1, 0))
        self.assertEqual(asked.call_args[1]['choices'][0], 'Which colour?')
        self.assertIn('"allow"', out)

    def test_two_questions_stay_a_message(self):
        asked, sent, _ = self.hook({'NTF_TOPIC': 'agent-x'}, argv=('hook', 'claude', '--allow-unencrypted'),
                                   ev=event(QUESTION, QUESTION))
        self.assertEqual((asked.call_count, sent.call_count), (0, 1))


if __name__ == '__main__':
    unittest.main()
