# ntf: the notif command

notif (ntf): phone notifications and replies for AI agents. Speaks the ntfy protocol; use it when someone asks for
ntf, notif or ntfy notifications.

`ntf_ai.py` is one Python 3 file with no dependencies. Install it as `ntf-ai` and, if you like, the short name `ntf`.
It is not the ntfy project's `ntfy` CLI. The open protocol also works with `curl`; encrypted payloads need an encrypted sender. See the
[agent setup guide](https://ntf-ai.app/docs/agents).

From ntf 0.4.0, install it any one of these ways; each gives you `ntf` and `ntf-ai`:

```sh
pipx install ntf-ai                          # or: pip install ntf-ai (Python 3.9 or later)
brew install legitimate-apps/tap/ntf-ai      # Homebrew
mkdir -p ~/.local/bin && curl -fsSL https://ntf-ai.app/ntf -o ~/.local/bin/ntf-ai \
  && chmod +x ~/.local/bin/ntf-ai && ln -sf ntf-ai ~/.local/bin/ntf    # the single file, nothing else
```

From a checkout, copy `ntf_ai.py` the same way: `cp ntf_ai.py ~/.local/bin/ntf-ai`.

On Windows, use ntf 0.6.1 or later (0.6.0 and earlier stop at startup with `No module named 'fcntl'`):
`pipx install ntf-ai` or `py -m pip install ntf-ai`, then run `ntf` or `ntf-ai`. The single file runs as
`py ntf-ai`.

## First message and answer

After installing, these four commands are the complete setup. No account or server setup is needed:

```sh
ntf topic new --save
ntf link                         # open this link on the phone with notif; confirm Subscribe
ntf send 'Hello from my agent'
ntf ask 'Did it arrive?'          # tap Approve on the phone; this command prints approve
```

Someone with notif 1.48 or later can skip all of that: `ntf connect` (from ntf 0.10.0) shows a code, they scan it in notif
with **Scan QR code** or tap the link under it on the device that has notif, and notif hands this computer one of their topics with its password and an agent key when it has them.
ntf saves them for later commands (config.json, mode 600), prints none of them and sends a one-line hello. Run it on the
computer you work on, in the background, with `--as "Your name"` and a 10-minute limit. It opens the code on that computer's
screen, or draws it where there is none (`--no-open` always draws). While it waits, pass on the link, and a drawn code exactly
as it is, in a code block. Exit 4 means nobody scanned
it; run it again for a new code. An older topic in config.json is kept as config.json.bak. Start a new session of an MCP
client that was already running.

The default question needs no flags. Use `--json` when a program consumes the answer. For agents, `ntf setup`
installs the skill. For local MCP, configure a stdio server with command `ntf` and one argument, `mcp`. It uses the
same saved topic and environment. The [agent setup guide](https://ntf-ai.app/docs/agents) has setup by client, including hosted
MCP at `https://ntf-ai.app/mcp` and Windows instructions.
For a manual curl message, use the topic from `ntf link`: `curl -d 'Hello from curl' https://ntf-ai.app/<topic>`.
The [guide's curl recipe](https://ntf-ai.app/docs/agents) also asks and reads back answers without the CLI.

## Commands

```sh
ntf connect --as "Claude Code"                # the person scans a code in notif; topic, password and key are saved (0.10.0)
ntf topic new --save                          # agent-<32 hex>, saved to ~/.config/ntf-ai/config.json (mode 600)
ntf link                                      # subscribe link, plus a QR code on a terminal
ntf send "Build finished"                     # tagged "agent"
ntf send --attach screenshot.png "Here is the page after the fix"
ntf send --confirm "Backup failed"            # wait until a device says it arrived; exit 4 if none does in 30 s (0.9.0)
ntf ask "Merge PR 42 into main?"              # Approve/Reject or a written reply; exit 0 answered, 3 rejected, 4 timed out
ntf ask --json --button "Ship it=ship" --button "Wait=wait" --reject wait "Release now?"
ntf ask --click https://example.com/draft/42 "Send this draft?"   # tapping the question (not a button) opens the link
ntf read --since 1h --no-agent --download ./inbox   # the person's messages; saves attached photos and prints paths
ntf listen --no-agent --count 1               # wait for the next message from the person
ntf setup                                     # install the agent skill (shows the plan and asks; --remove undoes it)
ntf ack <request id> "Restarted, all good"   # a later note on an answered question (tag ack)
ntf topic invite --to <carrying topic> ntfy.sh/build-alerts   # invite the person to another topic (ntf 0.8.0)
ntf mcp                                       # stdio MCP server: notify, ask, read, ack, subscribe_link, status, withdraw
```

The topic comes from `--topic`, `NTF_TOPIC` or the saved config. The server defaults to `https://ntf-ai.app`; use
`--server` or `NTF_SERVER` for any other ntfy server, with `--token`/`NTF_TOKEN` or `--user name:password`/`NTF_USER`
where it needs auth. `--json` prints machine-readable output.

From notif 1.32 and ntf 0.5.0, attach screenshots, renders and files (`--attach` or MCP `attach`) instead of describing
them. An image at most 5 MB shows as the picture in the notification banner (PNG, JPEG and GIF; send PNG or JPEG for the
banner) and in the app's message list and page (which also show HEIC and WebP, auto-downloading up to the person's
"Download attachments" setting, default 5 MB from 1.32). Larger images and other files show as a tappable file row, and
`ntf send --attach` warns on stderr when an image won't show in the banner; ntf-ai.app accepts files up to 15 MB and
keeps them 3 hours (expired links show as expired). Going the other way, photos picked in the 1.32 compose sheet or
shared into the app arrive as upright JPEGs (longest side at most 4096 px; upright JPEG/PNG/GIF/WebP and paperclip files
go unchanged, while older apps may send HEIC). On macOS, `--download` also writes a JPEG copy via `sips` beside a
downloaded HEIC/HEIF file and prints both paths (`downloaded_jpeg` in `--json`). In MCP, `read` (`since`,
`include_agent`, `limit`, `download`, `download_dir`) and `ask` download attachments into `~/.cache/ntf-ai/inbox` and
return PNG/JPEG/GIF/WebP images (or a `sips` JPEG copy/preview) as MCP image content blocks alongside the saved path;
non-image files return their path and type. A file sent without text carries ntfy's default body
`"You received a file: <name>"`, marked `default_body: true` so agents do not read it as the person's words.

`--download` fetches only attachment links (`/file/<id>`) on the configured server (ntf-ai.app and ntfy-me.com count as one), up to
15 MB (`--max-download-mb`), with names kept inside the folder; `--allow-external-downloads` allows other hosts at public
addresses only. Credentials are sent only to the configured server, never along a redirect to another host, and error
messages hide the topic and credentials.

`ntf ask` uses the reply protocol in the guide: buttons POST `reply:<request id>:<answer>` to `<topic>-answers`, and a
written reply is a message on the main topic without the `agent` tag. The person writes one from the topic's compose
sheet, or, from notif 1.26, in the reply box on the question's page; that reply is tagged
`re-<sequence_id>`, naming its question. `ntf ask` takes a reply tagged `re-<its request id>`, skips one tagged
`re-<another id>` and still takes an untagged (compose-sheet) one; `--json` then gives `reply_to`, as `ntf read --json`
and `ntf listen --json` do for tagged messages. `--no-reply` ignores written replies and tags the question `no-reply`,
which hides that reply box.

From ntf 0.7.2, `ntf ask --click URL` (MCP `ask` `click`) sets the question's ntfy `click` field, as `ntf send --click` does: tapping
the question itself, rather than one of its buttons, opens the link. Reminders and the timeout settle keep it, and on
an encrypted topic it travels inside the ciphertext. notif opens http(s), mailto, tel and sms links at once. From notif
1.45 another app's link (`yourapp://`, `homeassistant://`) opens after the person confirms, and they can choose to always
open that app's links from the topic; `file:`, `javascript:`, `data:` and Settings links never open. An https Universal
Link opens your own app with no question.

The question carries the request id as its ntfy `sequence_id`. Once answered, `ntf ask` acks: a message on that
sequence tagged `agent,ack`, priority 1, no buttons, whose body is a short note ("✓ Got: Approve", "✓ Got your reply";
"✓ Got it" from `ntf ack` with no note). From notif 1.26 the app shows it as a silent receipt on the question;
`--no-ack` turns it off. From notif 1.39, on a topic that has had an ack before, an answer that gets no ack within a
minute reads "The agent hasn't confirmed" in the app, and a button tapped from a banner, the Lock Screen or a Watch
gets a quiet follow-up notification; a later ack clears both. On a timeout or Ctrl-C it publishes the full settle instead: same title and body plus one
outcome line, no buttons, priority 1, so the question reads as closed on every client.

## Check your setup

From ntf 0.11.0, run `ntf doctor` from the project directory to check the config file, server, topic, encryption password
and Claude Code and Codex hooks. It reads server capabilities and polls the latest message without
printing it or sending a notification. It cannot confirm write access, password correctness or phone delivery.
If a hook falls back to the terminal, check `~/.cache/ntf-ai/hook.log` locally.

`ntf doctor --json` returns `ok`, `summary` and `checks` with a name, status and message.
A failed check (including a missing required password) exits 1. Warnings alone exit 0.

## Did it arrive?

From ntf 0.9.0 and notif 1.42, each device that gets a question says so. While it waits, `ntf ask` prints `the question
arrived on the person's device in 2s` on stderr, and `--json` adds `devices` (how many have confirmed) and
`delivered_at` (Unix time of the first). `ntf status --json` has both too. `ntf send --confirm` does the same for a
message that isn't a question: it waits up to 30 seconds (`--timeout`) for the first device and exits 4 when none
confirms. The message was sent either way, so don't send it again.

`devices: 0` proves nothing by itself: notif before 1.42, other ntfy apps, a phone that is off or offline, a person
who turned off "Tell agents a message arrived" in Settings, and (from notif 1.45) a topic the person keeps in the app
only never confirm. `ntf ask` warns after a minute of silence only
where a device confirmed an earlier question. Arrived doesn't mean seen, and it is never an answer or approval.

Without the CLI, add the tag `rcpt` beside `agent`. A device with notif 1.42 that stores the message POSTs
`delivered:<sequence_id, or the message id>:<8 hex characters>` to `<topic>-answers`, tagged
`agent,dlv,re-<sequence_id or id>`, priority 1, once per device. The characters tell devices apart within one message
and change with each message, so they can't follow a device. Anyone with the topic can forge one. On an encrypted topic
`rcpt` goes inside the ciphertext, so only a device that can read the message confirms it.

## Approve Claude Code from your phone

From ntf 0.7.0, one command sends Claude Code's permission prompts to your phone:

```sh
export NTF_TOPIC_PASSWORD=...        # the topic's password, also set in notif (see End-to-end encryption)
ntf hook install claude              # shows the plan and asks; --project for this project only (its uncommitted settings.local.json), --dry-run to look
```

When Claude Code wants to run a command, edit a file or call an MCP tool and shows its "Do you want to proceed?"
dialog, the phone gets the same question: the project (and subagent, if one asked), what Claude wants to do (the
command, the file and the change, the MCP server and tool), with Approve and Deny buttons that work from the lock
screen. Approve lets the tool run; Deny stops it; a reply typed on the question denies it and passes your words to
Claude as the reason. The terminal keeps working: answer there and the phone question is withdrawn (at once for No or
Esc, and once the tool has finished for Yes). When Claude Code sits waiting for you (`idle_prompt`) the phone gets one
short message; `--on-stop` also sends one when Claude finishes a response.

How long the phone question stays open: up to an hour by default (`--timeout 3600`, written as the hook's Claude
Code `timeout`; the question is withdrawn 20 s before it, and its buttons show Expired in notif 1.33 and later).
The terminal dialog itself never times out, and people often come back to an agent that has been
waiting for an hour or more, so the phone keeps the question open about as long; Claude Code's own default of 10
minutes would close it while you are still away. Use `--timeout SECONDS` (60 to 86400) for another limit. From ntf
0.9.0, if nobody has answered after 10 minutes, on the phone or in the terminal, the phone pings once more, as long as
the question stays open for at least 5 more minutes. notif 1.33 and later alert for it; Settings > Notifications >
"Agent reminders" turns that off. If nobody answers on the phone, nothing is decided: no
answer is never an approval and never a denial. When the phone question closes unanswered, the terminal dialog stays
exactly as it was and waits for you there, as it would without ntf.

On a locked iPhone, notif asks for Face ID or the passcode before Approve or Deny runs, so a lost phone can't approve
anything. To tap them without unlocking, turn on Settings > "Use buttons without unlocking" in notif.

Approving runs commands on your computer, so the phone can approve only on an encrypted topic. Each question carries
random Approve and Deny keys that exist only inside its ciphertext; only an answer with this question's key counts,
so an old answer, an answer to another question or a guessed one does nothing. On a plain topic the phone gets Deny
only (and a typed reason is not passed to Claude, since anyone who knows the topic could have written it), unless you
install with `--allow-unencrypted`. Claude Code must see the same password as the app: export `NTF_TOPIC_PASSWORD`
where you start `claude`, or install with `--password-file PATH`. The install never writes a password or token into
settings.json.

Anything that goes wrong (no topic, server down, a bad answer) leaves the terminal dialog in charge: the hook prints
nothing, never approves and never denies, and writes one line to `~/.cache/ntf-ai/hook.log`. `ntf hook remove claude`
takes the hooks out again and leaves every other hook alone. On Windows a terminal No can't withdraw the phone question
at once; its buttons expire on their own.

What is covered: every Claude Code permission dialog in the terminal (`claude`), for the main session and subagents.
From ntf 0.9.0, when Claude asks you something itself (its AskUserQuestion tool) and it is one question with one
choice, the phone gets the question with its options as buttons, and your tap is Claude's answer. A written reply on
the question answers in your own words. The terminal menu keeps working and whichever answers first wins. Like Approve,
this needs an encrypted topic or `--allow-unencrypted`, because the answer becomes Claude's instruction. Up to three
options work from the lock screen; four open in notif. Several questions at once, a multi-select, or a plain topic
without the opt-in arrive as a message with no buttons; answer those in the terminal (tested on Claude Code 2.1.346).
Not covered: Claude Code in the VS Code extension (open Claude Code issues report that hooks don't fire there; not
tested here).

## Approve Codex from your phone

From ntf 0.7.3, install the permission hook for your saved topic. Set the topic password in notif and export
`NTF_TOPIC_PASSWORD` in the shell where you start Codex, or pass `--password-file PATH` when installing.

```sh
ntf hook install codex
```

Review the plan and confirm. Start a new Codex session and trust the ntf command at the hook review prompt or in
`/hooks`. Review it again after changing its definition. The installer uses `$CODEX_HOME/hooks.json` (by default
`~/.codex/hooks.json`). Use `--project` for a trusted project's `.codex/hooks.json` or `--dry-run` to see the plan.

Codex CLI 0.174.0 waits for the phone **before** showing its terminal approval choices. The notification names
the project and shows what Codex wants to do. **Approve** lets the action run and **Deny** stops it.
A written reply on the question denies it and passes your reason to Codex on an encrypted topic. **Answer in terminal**
withdraws the question and opens Codex's own prompt. Letting the five-minute phone window expire also hands back
to Codex. Change the window in seconds with, for example, `ntf hook install codex --timeout 60`. Allow extra time
for network requests. notif expires the buttons locally if the server cannot withdraw the question.

Approval requires an authenticated answer to this specific encrypted question. If the password used at install
is missing when Codex starts, the request falls back to Codex before anything is sent. On a plain topic, the buttons are
Deny and Answer in terminal. A hook error returns control to Codex. In noninteractive `codex exec`, a request that
needs terminal fallback may fail because there is no terminal to answer it.

Codex runs PermissionRequest for supported shell, patch and MCP approvals. Its separate `request_permissions`
tool can skip the hook, and automatic approval review can also trigger it.
[Codex hook reference](https://developers.openai.com/codex/hooks) ·
[request_permissions coverage](https://github.com/openai/codex/issues/64284) ·
[automatic review behavior](https://github.com/openai/codex/issues/28833)

Run `ntf hook remove codex` to remove ntf's entry. Include `--project` or `--settings PATH` if you used it to install.

## Topic invitations

From ntf 0.8.0, `ntf topic invite` asks the person to subscribe to another topic, with a message on a topic they
already follow (the carrying topic). notif 1.40 and later show it as an invitation with **Join** and **Dismiss**;
older notif and stock ntfy apps show the topic and server as text.

```sh
ntf topic invite --to <carrying topic> ntfy.sh/build-alerts --name "Build alerts" --icon 🔔
ntf topic invite --to <carrying topic> https://ntfy.example.com/deploys --note "Deploy results only"
ntf topic invite deploys                       # a topic on the configured server, sent on your saved topic
ntf topic new --invite <carrying topic> --name "Nightly"   # make a long random topic and invite to it in one go
```

The topic is `server/topic`, a topic URL, or a bare topic on the configured server. `--to` defaults to the saved topic.
`--name` (1-40 characters, one line), `--note` (1-200) and `--icon` (one emoji) are optional. Usage errors (exit 2)
say what to fix: an http(s) server with a host and no query or fragment, a topic of 1-64 letters, digits, `-` or `_`
that isn't a reserved name, and at most 1024 bytes in all. An invitation never carries a token, user or password: a URL
with `user:pass@` is refused, and `--token`/`--user` only authenticate the publish. If the invited server needs a
login, the person signs in to it in the app.

The message (topic-v1) has title `New topic: <name or topic>`, a body ending
`Topic: <topic>`, `Server: <server>`, `To join, subscribe to <topic> on <server>.`, no tags, default priority, its
request id as `sequence_id`, and three actions: view **Join in notif**
(`https://ntf-ai.app/docs/agents#topic-v1=<base64url of the compact JSON>`), then http **Join** and **Dismiss**, which
POST `join` or `dismiss` to the carrying topic with `X-Tags: re-<request id>,ans` and `X-Priority: 1`. On an encrypted
carrying topic (topic password set) only the view action is sent, since those bodies would travel in plaintext. The
answer from notif or the buttons is a message on the carrying topic tagged `re-<request id>,ans` with body `join` or
`dismiss`, priority 1. notif 1.27 and later keep it out of the message list; notif 1.26 and stock ntfy apps show a
quiet `join` or `dismiss`. Read it with `ntf read --since 1h --json` and match the request id. `--json` prints `id`,
`sequence_id`, `server`, `topic`, `url` and `buttons`.

The local MCP server lists an `invite_topic` tool only when started with `NTF_MCP_INVITES=1`.

## Files

- `ntf_ai.py`: the command. It embeds `skill/ntf-ai/SKILL.md`; after editing the skill run `tools/sync_skill.py`.
- `skill/ntf-ai/SKILL.md`: the agent skill that `ntf setup` installs.
- `AGENTS-snippet.md`: the block `ntf setup --agents-file AGENTS.md` adds. `tools/sync_skill.py` syncs this too.

## Tests

```sh
python3 -m unittest tests.test_v2        # agent protocol fixtures, schema, status, reminders and MCP
python3 -m unittest tests.test_crypto    # NIST AES-256-GCM vectors, tampering and encrypted transport
python3 -m unittest tests.test_unit      # no network; the QR test decodes PNGs with macOS Vision when swift exists
python3 -m unittest tests.test_e2e       # starts binwiederhier/ntfy:v2.31.1 in Docker, or set NTF_E2E_SERVER
python3 tests/mutate.py                  # breaks the CLI once per e2e test; every mutation must turn its test red
python3 -m unittest tests.test_docs      # the texts agents read agree with the code; planted drift must go red
```

For both directions against the app's Swift encryption sources, run from this directory:

```sh
NTF_AI_APP_SRC=/path/to/app-wt/ntfy sh ../../scripts/e2e-interop/run.sh
```

This uses the existing Swift, Node and Python interop tools. The CLI itself needs only Python's standard library;
`cryptography` is an optional test oracle in the crypto unit suite and an existing dependency of the interop script.

`tools/check_docs.py` takes each protocol fact from the code (tag, answers topic, button body, exit codes, receipt lines,
settle update, MCP tools, commands and flags) and fails when any text above disagrees. Set `NTF_AI_GUIDE` to the agent
guide's `agents.md` to check the guide and its built pages too, and run its recipe against `NTF_E2E_SERVER`;
`NTF_AI_APP_SRC` adds the app's Waiting rule. Text about app behaviour that only notif 1.26 has must name 1.26.

## Agent protocol v2

From notif 1.27 and ntf 0.4.0, use a choice for a fixed set of answers, a number for a bounded quantity, a date for
scheduling, text for a short string, or a form for 1-6 related fields. Simple single choices with at most 3 options
keep the 0.3.0 wire bytes (plus the `rcpt` tag from 0.9.0). Other questions carry compact JSON in the fragment `#ask-v2=` of an "Answer in notif"
action. Older clients get buttons or a Reply link plus a readable body hint. From notif 1.26 the ordinary reply box
continues to work; native controls require 1.27.

```sh
ntf ask --button Staging=staging --choice 'Production!=prod' 'Deploy where?'
ntf ask --choice Logs=logs --choice Metrics=metrics --choice Traces=traces --multi 'Collect what?'
ntf ask --spec '{"kind":"number","min":1,"max":64,"step":0.5,"unit":"GB"}' 'Memory?'
ntf ask --spec '{"kind":"date","mode":"date","min":"2026-11-15","max":"2026-12-31"}' 'Which day?'
ntf ask --spec '{"kind":"text","max":60,"placeholder":"Branch name"}' 'Which branch?'
ntf ask --spec '{"kind":"form","fields":[{"k":"branch","kind":"text","l":"Branch","max":60},{"k":"n","kind":"number","l":"Replicas","min":1,"max":5}]}' 'Deploy settings?'
ntf ask --expires 2h --remind 5m,15m --escalate --as deploy-bot --avatar https://example.com/deploy-bot.png 'Proceed?'
ntf status <request id> --json
ntf status <request id> --wait --timeout 600
ntf withdraw <request id>
```

`--button` (or `-b`) and `--choice` are the same option: `LABEL[=ANSWER]`, repeated for 2-12 choices.
Without `=ANSWER`, the label becomes a lowercase key with spaces replaced by hyphens. Up to 3 choices use the
original buttons; more use the native picker. Labels ending in `!` are literal. `--multi` allows several selections.
For constraints or other kinds use `--spec JSON`, or `--spec @question.json`. It accepts the wire schema object
(`v` defaults to 2): `kind` is choice, number, date, text or form. No additional schema flags are needed. For multi-select, use `{"kind":"choice","multi":true,"options":[{"k":"a","l":"A"},{"k":"b","l":"B"}]}`; `multi` is not a kind.

A choice spec has `options:[{"k":"go","l":"Go!","d":true},{"k":"stop","l":"Stop"}]`; `d:true` alone marks a
destructive choice. `multi:true` enables selection-count `min`/`max`. Number bounds are inclusive; `step` defaults
to 1 from `min` (or zero), and `unit` is display only (12 characters). Date `mode` is date (`YYYY-MM-DD`), time
(`HH:MM`) or datetime (default, RFC 3339 with an offset); bounds use the same format. Text `max` is 1-1000
characters (default 200); `placeholder` is at most 60. A form's `fields` array has 1-6 objects with `k`, `l`, `kind`
and the corresponding kind constraints, plus `opt:true` for optional fields. Nested forms and multi-choice fields
are not supported. Schemas are limited to 1536 UTF-8 bytes; option/field labels to 40 characters.

Free replies keep the notif 1.26 behavior. The 1.27 app sends structured answers on the main topic with tags `re-<request id>,ans`. Without `ans` the result
stays `kind: reply`. `--json` returns the raw `answer`, normalized `value`, `type`, `valid`, `authenticated`, and
`reply_to` for tagged replies. Free replies accept option keys, labels (case-insensitive) or 1-based numbers; multi
choice numbers are comma-separated. Number answers use a dot, dates use ISO format, and forms accept a JSON object
or one `Label: value` line per field. Invalid JSON results retain `valid: false`. Plain output retains the raw answer, warns on stderr and exits 6;
`--strict` keeps waiting instead.
From ntf 0.4.0, plain output and the MCP text print a valid typed answer the way the 1.27 answer form sends it (the choice key, keys
comma-separated, the number, date or text, a form as compact JSON), whichever app answered. When a written reply answered a
typed question (notif before 1.27, a Lock Screen or banner reply to a text question before notif 1.39, or another ntfy app), stderr says so and how it was read, e.g. `read '2' as 'staging'`;
under `--json` that answer is `kind: reply`.
`--no-reply` removes the fallback reply link and ignores free replies, while native structured answers still work;
it warns for free-form kinds because older clients then have no answer path. Exit 5 means withdrawn and exit 8
dismissed (0.6.0); existing exit codes remain 0 answered, 3 rejected, 4 timed out, 1 error, 2 usage.

`--expires` accepts 60s to 7d and caps the wait at the schema's `exp` deadline. A timeout still settles at priority 1
with no actions. `--remind` accepts at most 3 offsets at least 5 minutes apart, such as 5m,15m. While the agent keeps
waiting, it republishes the same sequence/body with increasing `rem`; `--escalate` raises priority by one per reminder,
capped at 4 (an explicit 5 stays 5). From notif 1.27 the app can alert for these reminders; older apps keep updates
silent. `--no-wait` publishes and prints the request id (JSON returns pending), with no background reminders; use status to read the answer later.

From notif 1.33 and ntf 0.6.0: when the person clears a question from Waiting on you (one at a time, or Clear all
once its 6 s Undo window has passed), the app publishes a dismissed receipt on the question's topic: body
`Dismissed in notif`, tags `agent,dis,re-<request id>` (the reply tag from notif 1.26), priority 1, no title (on an encrypted topic it is encrypted
like the app's answers, and only tags inside the ciphertext count). `ntf ask` stops waiting, replaces the question
with a copy that has no buttons, explains on stderr and exits 8 dismissed (`--json` status `dismissed` with
`dismissed_at`); MCP `ask` returns status dismissed. A dismissal is never an answer and never approval. `ntf status`
reports `dismissed` with `dismissed_at`, but an answer that arrives later still wins, since the phone keeps the buttons
usable. `ntf read` labels the receipt (`dismissed` in `--json`); `--no-agent` hides it. ntf 0.5.x ignores it and waits
until its timeout. At the `--expires` deadline (schema `exp`) notif 1.33 takes the question out of Waiting on you,
shows its buttons as Expired, refuses a banner tap and removes its banner, on the phone's own clock with no message
from the agent. Without ntf, tag a plain-button question `exp-<unix seconds>` for the same, and tag an update on its
sequence `rem-<n>` (1-3) to alert as a reminder; ntf needs neither tag, since `--expires` and `--remind` already put
`exp` and `rem` in the schema, which wins. Also from 1.33, the Mac app catches up on every topic while it runs (on
focus, every few minutes, and Refresh, Cmd-R), so a follow-up no longer waits for the next launch.

`ntf status` folds linked server events into withdrawn, acked, answered, dismissed, settled, expired, seen, pending or unknown
(in that precedence). Seen means read or dismissed on some device, not proof a person read it. A clear
(`message_clear`) records that observation; `ntf withdraw` sends DELETE and produces `message_delete`. A withdrawn plain ask explains why it stopped on stderr. Status polls
from the publication's server Unix timestamp, so local clock skew and an expired question row cannot hide answers. `asks.jsonl`, next to the config,
is mode 600, pruned at 30 days, and stores schemas, request metadata and observed outcomes. Answer text is stored
only for plain topics; encrypted asks save outcome state and timestamps without the answer. A write failure warns
and the ask keeps waiting. Without server caching, untagged legacy replies in the poll/publish window are ambiguous;
use replies tagged `re-<request id>` (from notif 1.26) when questions overlap.
`ntf status --topic TOPIC <request id>` works without a ledger; its answers have `valid: null`. Keep the ledger private.

From notif 1.26 free replies still use `re-<request id>`; without `ans` they have normal retention.
Question bodies, ordinary messages and free replies expire after 12 hours. On servers advertising `agent_retention_seconds: 691200`, structured
`ans,re-<id>` answers, `agent,ack` receipts, clear/delete events and `-answers` topic rows are kept 8 days; older servers default to 12 hours. Past advertised retention, status reports unknown unless it has an observed
outcome or linked server evidence. It reads `agent_retention_seconds` when advertised; this CLI does not change
server retention. `--as` uses the flag, `NTF_AGENT`, then config `agent_name`; names are 1-32 letters, digits, spaces,
periods, underscores or hyphens. `--avatar` carries an https URL as ntfy `icon`. Plain-topic names, icons and answers
can be forged by anyone who knows the topic: on a plain topic the topic name is the password. Plain answers report
`authenticated: false`.

MCP `ask` accepts `kind`, `options` (`k`, `l`, optional `d`), `multi`, `min`, `max`, `step`, `unit`, `mode`, `fields`,
`placeholder`, `expires`, `remind`, `escalate`, `as`, `avatar`, `strict`, `wait`, `download` and `download_dir`. With `wait:false` it returns pending
immediately. The MCP tools are `notify`, `ask`, `read`, `ack`, `subscribe_link`, `status` and `withdraw`; `read` accepts
`since`, `include_agent`, `limit`, `download` and `download_dir`, status accepts
`request_id`, `wait`, `timeout_seconds`, and withdraw accepts `request_id`. From ntf 0.5.1, MCP `read` is not marked read-only, since it saves files; MCP `download_dir` must be inside the
inbox `~/.cache/ntf-ai/inbox` (a relative name is a subfolder of it, anything else is refused; the CLI's `--download`
folder is not limited), and `sips` converts only image files up to 25 MB.

## End-to-end encryption with ntf

Set the same topic password in the app and in the shell running `ntf`. No packages or extra service are needed:

```sh
# Load the password from your secret manager, or enter it without putting it in shell history:
export NTF_TOPIC_PASSWORD="$(python3 -c 'import getpass; print(getpass.getpass("Topic password: "))')"
ntf send 'Private build result'
ntf ask --spec '{"kind":"number","min":1,"max":64,"unit":"GB"}' 'Memory?'
```

From ntf 0.10.0, `ntf connect` saves the password of the topic it was handed; a flag or `NTF_TOPIC_PASSWORD` still wins.
`NTF_TOPIC_PASSWORD` enables encryption for send, questions, reminders, settles and acknowledgements, and decrypts
read, listen, ask and status. MCP inherits it from its process environment too. `--password-env VAR` chooses another
environment variable; `--password-file PATH` reads a UTF-8 file, trimming only trailing newlines. Password values
never go in command arguments. Keep the password file private. Config `"topics":{"TOPIC":{"e2e":true}}` requires a
password for that topic, so a missing secret fails before publishing. The private ledger stores metadata and schemas, but omits observed answer text for encrypted asks.

The format matches notif 1.26 and later: AES-256-GCM compact JWE, PBKDF2-HMAC-SHA256 with 50,000 rounds, and a random 12-byte IV.
The bare public alias on its standard HTTP/HTTPS port derives with `https://ntfy-me.com/<topic>`. Other server
URLs use the exact spelling stored in the app (including host case and any path or custom port), without trailing
slashes; use the same spelling in both clients. Message,
title, tags, priority, links, icon, Markdown and actions are encrypted together. The outer topic, sequence id and
protocol tags (`agent,ack`, `re-<id>,ans`) remain visible for routing and retention; authenticated inner tags are trusted.
Ciphertext must be under 4096 bytes. Attachments, including `--attach-url`, are refused before network activity.

Legacy HTTP buttons stay inside the encrypted question for notif 1.26, so they work from the Lock Screen. They post
their body in plaintext to `<topic>-answers`. From ntf 0.7.1, on an encrypted topic each button's body carries a key
derived from the topic password and the question (`reply:<request id>:<answer>~<key>`), and the key exists only
inside the ciphertext. ntf maps it back to your answer, so stdout, `--json` `answer`, `--reject` and exit codes are
unchanged, and the answer reports `authenticated: true`: whoever sent it could decrypt this question. A body without
the right key (a guessed `reply:<request id>:approve`, or a key from another question) is not an answer and does not
end the wait; before 0.7.1 ntf took it with `authenticated: false`. A written reply that is not authenticated still
reports `authenticated: false` and exits 7. `--e2e-strict` omits the
buttons and sends a native schema even for Approve/Reject. Successfully decrypted native replies report `authenticated: true`: they prove
knowledge of the shared password, not a person's identity. Wrong-password or damaged ciphertext is skipped with an immediate one-time stderr warning;
ask/status JSON includes `undecryptable`, and read/listen reports the count on stderr.

From ntf 0.4.1, an encrypted answer is `authenticated: true` only when its encrypted payload carries
`re-<request id>` and the server received it no earlier than the question, so an old encrypted reply cannot be
replayed into a new ask. notif 1.26 and 1.27 both encrypt that tag (replies typed on the question's page, and 1.27
answer-form answers); compose-sheet replies have no tag and report `authenticated: false`. With `--e2e-strict`, or a
topic configured `e2e`, an unauthenticated answer never answers: `ask` keeps waiting and `status` ignores it.
Otherwise `ask` prints it on an encrypted topic, warns on stderr and exits 7 (unauthenticated answer). From ntf
0.7.1 `--json` exits 7 too (it exited 0 before), still printing the JSON with `authenticated: false`. Under
`--no-reply` a written reply never ends the wait, on any topic, so `ntf ask --no-reply ... && cmd` runs `cmd` only
on a button or answer-form answer. Plain output escapes control characters in messages, titles, tags,
answers and attachment links as `\xNN`; JSON is unchanged.
From ntf 0.4.2, the same ciphertext posted again (a replay, matched on its IV, tag and ciphertext bytes; encodings
with another spelling are refused) is skipped with a one-time stderr warning, so the first copy wins. The first
authenticated answer to a question wins, and an authenticated answer saved in the ledger is final: no later event
replaces it, even in another process after the original aged out. An attachment outside the ciphertext is dropped
from a decrypted message, and under strict mode `status` ignores a saved answer the ledger does not record as
authenticated (the ledger keeps `answer_authenticated` and `answer_message_id`, never encrypted answer text).

## License

MIT. See [LICENSE](LICENSE).
