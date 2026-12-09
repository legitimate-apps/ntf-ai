# SPDX-License-Identifier: MIT
"""`ntf ask --click URL` (issue #143): the question carries the ntfy `click` field, like `ntf send --click`.

NTF-AI opens it when the question itself, not one of its buttons, is tapped. Reminders and the timeout settle
republish the question on the same sequence, so they must keep the link or the replaced notification loses it.
"""
import os
from pathlib import Path
import sys
import unittest
sys.path.insert(0, os.environ.get('NTF_CLI_DIR', str(Path(__file__).resolve().parents[1])))
sys.path.insert(0, str(Path(__file__).resolve().parent))
import ntf_ai as n
from test_release_071 import FakeClient, ASKED, clock

URL = 'https://example.com/card/42'


def ask(client, **kw):
    return n.ask(client, 't', 'Send this draft?', request_id='R', accept_reply=False, ack=False, timeout=3,
                 clock=clock(), wall_clock=lambda: ASKED, **kw)


class AskClick(unittest.TestCase):
    def test_question_and_its_settle_carry_click(self):
        c = FakeClient(lambda c: [], encrypted=False)
        res = ask(c, click=URL)
        self.assertEqual(res['status'], 'timeout', res)
        self.assertEqual(c.calls[0].get('click'), URL)            # the question
        self.assertEqual(c.calls[-1].get('sequence_id'), 'R')     # the settle replaces it...
        self.assertEqual(c.calls[-1].get('click'), URL)           # ...and keeps the link

    def test_no_click_sends_no_click(self):
        c = FakeClient(lambda c: [], encrypted=False)
        ask(c, settle=False)
        self.assertFalse(c.calls[0].get('click'))

    def test_cli_flag_and_mcp_schema(self):
        p = n.build_parser() if hasattr(n, 'build_parser') else None
        if p is not None:
            self.assertEqual(p.parse_args(['ask', '--click', URL, 'Q?']).click, URL)
        src = Path(n.__file__).read_text()
        self.assertIn('sp.add_argument("--click", metavar="URL", help="URL to open when the question itself', src)
        self.assertIn('click={"type": "string", "description": "URL opened when the question itself', src)


if __name__ == '__main__':
    unittest.main()
