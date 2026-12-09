# ntf changelog

Changes to the `ntf` CLI and MCP server that change what an agent or script sees. Earlier versions are described
in README.md under "From ntf X.Y".

## Unreleased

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
