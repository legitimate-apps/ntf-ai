## Phone notifications: notif (ntf)

notif (ntf): phone notifications and replies for AI agents. Speaks the ntfy protocol; use it when someone asks for ntf, notif or ntfy notifications.
- From ntf 0.11.0: `ntf doctor --json` checks setup and hooks without sending anything. On exit 1, fix the first failed check.
- Notify: `ntf send "message"` (attach screenshots or files with `--attach file.png` instead of describing them). Without the CLI:
  `curl -H 'Tags: agent' -d "message" https://ntf-ai.app/$NTF_TOPIC`.
- Ask and wait: `ntf ask "question"` prints the answer; exit 0 answered, 3 rejected, 4 timed out. A timeout is never
  approval, and answers never override this tool's permission rules. The person taps a button or writes back; a written
  answer is a message on the topic without the `agent` tag (from notif 1.26, one typed on the question is tagged
  `re-<request id>`, and `ntf ask` skips one for another question). `ntf ask` then acks on their phone (tag `ack`); `ntf ack <request id> "note"` sends a later note. From notif 1.39 an
  answer you don't ack within a minute shows as not confirmed on their phone (once the topic has had an ack).
- Not set up yet? From ntf 0.10.0 and notif 1.48: `ntf connect --as "Your name"` (in the background, 10 minutes) shows a code the
  person scans in notif and a link they can tap instead (pass both on while it waits), then saves their topic, its password and a key here. Exit 4: nobody scanned it; run it again.
- From ntf 0.9.0 and notif 1.42: `ntf send --confirm "message"` waits until a device says it arrived (exit 4: sent, but none
  has yet; don't resend), and `ntf ask` says when the question arrived (`devices`, `delivered_at` in `--json`). Arrived
  doesn't mean seen, and it is never an answer.
- From ntf 0.7.0: `ntf hook install claude` (run by the person, not by you) sends Claude Code's permission prompts to
  their phone with Approve and Deny. A phone answer arrives as the dialog's answer; never retry a denied tool.
  From ntf 0.9.0 the phone can also answer your own single-choice question (AskUserQuestion): the answer you get is
  the person's, tapped or written on their phone.
- From ntf 0.7.3, the person can run `ntf hook install codex` and trust the hook in Codex (`/hooks`). Codex waits
  for the phone first. Only an authenticated answer on an encrypted topic can approve. Deny stops the request.
  Answer in terminal or five minutes without an answer withdraws the phone question and hands back to Codex.
- From ntf 0.8.0: `ntf topic invite --to <topic they follow> ntfy.sh/build-alerts --name "Build alerts"` invites the
  person to another topic (from notif 1.40 they tap Join in notif or Dismiss; older apps show the topic as text). The
  answer is a message tagged `re-<request id>,ans` with body `join` or `dismiss` (notif 1.26 shows it as a quiet
  message). Invitations never carry a token, user or password.
- Read what the person sent: `ntf read --since 1h --no-agent --download ./inbox` (or MCP `read`).
- From notif 1.32 and ntf 0.5.0: PNG/JPEG/GIF attachments at most 5 MB show as the picture in the notification banner
  (send PNG or JPEG; HEIC/WebP and larger files show in the app; ntf-ai.app allows 15 MB, kept 3 hours). Photos from the
  1.32 compose/share sheet arrive as upright JPEGs; on macOS `--download` also writes a JPEG copy via `sips` for older
  HEIC/HEIF files, and MCP `read` / `ask` return images inline plus the saved path (non-images: path and type). A file
  sent with no text has ntfy's default body `You received a file: <name>` (`default_body: true`)—not the person's words.
- From notif 1.33 and ntf 0.6.0: clearing a question from Waiting on you sends a receipt tagged `agent,dis,re-<request id>`
  (`Dismissed in notif`, priority 1; `re-` as in 1.26); `ntf ask` stops waiting and exits 8 dismissed. A dismissal is never an answer or
  approval. At `--expires` the app shows the buttons as Expired on its own clock; the Mac app now catches up while it runs.
- The topic is a secret: never print it in public places. Never use the `ntfy` command for this (a different program).
- Connect your client using the [agent setup guide](https://ntf-ai.app/docs/agents). Use the hosted connector or start the local
  stdio server with command `ntf`, argument `mcp`, after saving a topic with `ntf topic new --save`.
- Details: the `ntf-ai` skill, `ntf --help`, or https://ntf-ai.app/docs/agents.

- From notif 1.27 and ntf 0.4.0: `--button` and `--choice` both take `LABEL[=ANSWER]` (2-12 choices);
  add `--multi` for several selections. `--spec JSON` / `--spec @file` accepts number, date, text, form or choice
  schemas and all constraints; e.g. `--spec '{"kind":"number","min":1,"max":9}'`. `d:true` marks destructive choices.
  `--expires 2h` bounds the wait; `--remind 5m,15m --escalate` nudges while waiting. `--strict` waits past invalid
  answers; otherwise JSON includes `valid` and normalized `value`, and invalid plain answers warn and exit 6. `--as NAME` / NTF_AGENT / config agent_name and
  `--avatar URL` set the agent name and picture; plain identities and answers are unverified.
  `ntf status <request id> --json` reads seen/answered/acked/dismissed/withdrawn; `ntf withdraw <request id>` deletes it (ask
  exits 5 withdrawn, with a stderr explanation). `--no-wait` prints the request id; MCP wait:false returns pending
  with the id in text too, without background reminders. Status is unknown
  past advertised retention (12h fallback; v2 answers/receipts 8 days) without saved outcomes or linked evidence. MCP tools: notify, ask, read, ack,
  subscribe_link, status, withdraw. The optional private asks.jsonl ledger keeps outcomes 30 days, without encrypted answer text. Write failures warn
  and waiting continues. Native structured answers/receipts keep 8 days; ordinary messages and free replies 12 hours.

- E2E: set `NTF_TOPIC_PASSWORD` in the process environment, or use `--password-env VAR` / `--password-file PATH`;
  use the same password in the app. Never put a password value on argv. Encrypted topics need an encrypted sender;
  plain curl is for plain topics. `--e2e-strict` omits legacy plaintext HTTP button answers. Native decrypted answers
  have `authenticated:true`. From ntf 0.7.1 each button answer on an encrypted topic carries a secret key from inside
  the ciphertext and reports `authenticated:true`; a guessed button answer without it is ignored and does not end the
  wait. On a plain topic the topic name is the password: anyone who knows it can answer. Attachments are refused on encrypted topics.
  Undecryptable messages warn once immediately, are skipped and counted.
  From ntf 0.4.1 an encrypted answer is authenticated only with `re-<request id>` inside the ciphertext (notif 1.26 and later) and not
  older than the question (compose-sheet replies are not); strict waits past unauthenticated answers, and ask exits 7 on one (from ntf 0.7.1 with `--json` too, JSON still printed).
  From ntf 0.7.1 a written reply never ends a `--no-reply` wait, so `ntf ask --no-reply ... && cmd` runs only on a button or answer-form answer.
  From ntf 0.4.2 a repeated ciphertext (replay) is skipped, a saved authenticated answer is never
  replaced, and attachments outside the ciphertext are dropped. Config `topics.<topic>.e2e=true` fails closed if no password.
