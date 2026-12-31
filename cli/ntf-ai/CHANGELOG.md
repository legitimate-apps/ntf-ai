# ntf changelog

Changes to the `ntf` CLI and MCP server that change what an agent or script sees. Earlier versions are described
in README.md under "From ntf X.Y".

## 0.11.0

- New: `ntf doctor` says in its first line whether the setup works, and what to fix first: config file, server, topic, encryption
  password, login, and the Claude Code and Codex hooks. It sends nothing and prints no secret. `--json` for agents; exit 1 when a check fails.

## 0.10.0

- New: `ntf connect` (with notif 1.48 or later). It shows a code and a link; the person scans the code in notif, or taps the
  link on the device that has notif, and notif hands this computer one of their topics, with its password and an agent key when it has them. ntf saves them in config.json
  (mode 600), prints none of them, and sends a one-line hello. `--as NAME` tells the person who is asking, `--no-open`
  draws the code in the terminal instead of opening it on the screen, `--timeout` is 570 seconds. Exit 4: nobody scanned it.
  The handover is encrypted with a secret that is only in the code, and the server is asked not to keep it.
- config.json can hold a topic's password (`topics.<topic>.password`), which `ntf connect` writes. It applies to that topic
  only; `--password-file`, `--password-env` and `NTF_TOPIC_PASSWORD` still win.

## 0.9.0

- New: from notif 1.42, each device confirms that a question arrived. `ntf ask` says so on stderr, and its `--json`,
  MCP `ask`, `ntf status` and MCP `status` carry `devices` (how many confirmed) and, once one has, `delivered_at`.
  After a minute with none, `ntf ask` warns if a device confirmed an earlier question on the same topic. Waiting,
  answers and exit codes are unchanged.
- New: `ntf send --confirm "message"` waits up to 30 seconds (`--timeout`) for the first device to confirm and exits 4
  if none does. The message id is printed as soon as it is sent.
- New: an approval from `ntf hook` that nobody has answered after 10 minutes, on the phone or in the terminal, pings
  the phone once more, as long as the question stays open for at least 5 more minutes. The buttons stay the same and
  keep working from the lock screen. notif 1.33 and later alert for it unless "Agent reminders" is off.
- New: `ntf hook` lets the phone answer Claude Code's own question (its AskUserQuestion tool) when it is one question
  with one choice of 2 to 4 options: the options are the buttons, a written reply answers in the person's own words,
  and the terminal menu keeps working. It needs an encrypted topic or `--allow-unencrypted`. Several questions, a
  multi-select or a plain topic without the opt-in stay a message with no buttons, as before. No reinstall is needed.
- Questions carry one more tag, `rcpt`. notif 1.42 hides it; older notif and other ntfy apps show it with the other tags.
  On an encrypted topic it is inside the ciphertext.
- A confirmation is a message on `<topic>-answers`: `delivered:<request id>:<8 hex characters>`, tagged
  `agent,dlv,re-<request id>`. `ntf read` and `ntf listen` leave it out. ntf 0.8 and older ignore it in `ntf ask`.

## 0.8.0

- New: `ntf topic invite [--to CARRYING_TOPIC] TOPIC [--name ...] [--note ...] [--icon EMOJI]` sends a topic
  invitation (topic-v1) on a topic the person already follows. TOPIC is `server/topic`, a topic URL or a bare topic on
  the configured server; `--to` defaults to the saved topic. From notif 1.40 the person taps Join in notif or Dismiss;
  older notif and stock ntfy apps show the topic and server as text, plus Join and Dismiss http buttons on a plain
  topic. The answer is a message on the carrying topic tagged `re-<request id>,ans`, body `join` or `dismiss`,
  priority 1. `--json` prints `id`, `sequence_id`, `server`, `topic`, `url` and `buttons`.
- New: `ntf topic new --invite CARRYING_TOPIC` makes a long random topic and sends the invitation for it.
- Invitations never carry a token, user or password: a server URL with `user:pass@`, a query or a fragment is refused
  (exit 2). On an encrypted carrying topic only the Join in notif link is sent.
- MCP: an `invite_topic` tool, listed only when the server starts with `NTF_MCP_INVITES=1`. The default tool list
  is unchanged.

## 0.7.3

- From ntf 0.7.3, `ntf hook install codex` sends Codex PermissionRequest events to NTF-AI. Trust the installed
  command in Codex. Approve requires an authenticated answer on an encrypted topic. Deny stops the action.
  Choose Answer in terminal for Codex's own prompt, or wait for the phone window to expire (default five minutes,
  configurable with `--timeout`). Remove with `ntf hook remove codex`.

## 0.7.2

- `ntf ask --click URL` and MCP `ask` `click`: the question carries the ntfy `click` field, like `ntf send --click`,
  so tapping the question itself (not a button) opens the link. Reminders and the timeout settle keep it; on an
  encrypted topic it is inside the ciphertext. NTF-AI opens http(s), mailto, tel and sms links only, so open your
  own app with an https Universal Link. Thanks to MoonCaves (#143).

## 0.7.1

- Security: on an encrypted topic, each `ntf ask` button (default Approve/Reject, `--button`, `--choice`, typed
  `--spec` choices) now posts a key derived from the topic password and the question:
  `reply:<request id>:<answer>~<key>`. The key exists only inside the question's ciphertext, so someone who knows
  only the topic name can no longer answer by posting `reply:<request id>:approve` to `<topic>-answers`. Such a body
  is ignored and the wait goes on. ntf maps the key back, so stdout, `--json` `answer`, `--reject` and exit codes
  are as before, and a keyed answer reports `authenticated: true`. The same applies to MCP `ask`, `--no-wait` with
  `ntf status`, and reminders (the key is the same on every republish). Plain topics are unchanged: there the topic
  name is the password.
- Behavior change: `ntf ask --json` now exits 7 on an unauthenticated answer on an encrypted topic, like plain
  output. It still prints the JSON, with `authenticated: false`. Before 0.7.1 it exited 0.
- Under `--no-reply`, a written reply never ends the wait, on any topic (this already held; a test now pins it).
