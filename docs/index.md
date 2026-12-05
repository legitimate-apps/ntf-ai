---
title: NTF-AI
description: "NTF-AI is a free, actively maintained iOS app for ntfy. Get a push notification on your iPhone from any computer, script or server with one curl command."
---

# NTF-AI

Get a push notification on your iPhone or iPad from any computer, script, server or cron job with one
HTTP request. NTF-AI is an actively maintained iOS app for [ntfy](https://ntfy.sh), the open-source
push-notification service, forked from
[binwiederhier/ntfy-ios](https://github.com/binwiederhier/ntfy-ios). It's free on the App Store as
[NTF-AI](https://apps.apple.com/us/app/id6787782178?pt=128929335&ct=gh-docs&mt=8). It is not affiliated with or endorsed
by ntfy.sh or the ntfy project.

```sh
# Subscribe to a topic in the app, then from any terminal:
curl -d "Backup finished" https://ntf-ai.app/your-secret-topic
```

No account or API key: the topic name is the password, so pick a long random one.

## Common questions

**How do I get a notification on my phone when a script or long command finishes?**
Install the app, subscribe to a long random topic on ntf-ai.app, and add
`curl -d "done" https://ntf-ai.app/<topic>` to the end of the script (or `long-command; curl -d "exit $?" https://ntf-ai.app/<topic>`).
Recipes for Windows PowerShell, Python, cron, GitHub Actions and Home Assistant are on [ntf-ai.app](https://ntf-ai.app/?ref=gh-docs).

**How is NTF-AI different from the official ntfy iOS app?**
Both speak the ntfy protocol. NTF-AI is a fork that ships frequent updates. It adds end-to-end
encrypted topics, pinned topics, display names, a guided first-run setup with a "Send a test
notification" button, and many reliability fixes from ntfy's iOS issue backlog. See the
[changelog](https://github.com/legitimate-apps/ntf-ai/blob/main/CHANGELOG.md).

**Does it work with ntfy.sh or my own server?**
Any ntfy server works. From version 1.29, public ntfy.sh topics get instant banners, and so does a
self-hosted server with its usual `upstream-base-url: "https://ntfy.sh"` (or
`upstream-base-url: "https://ntf-ai.app"`). A topic that needs an ntfy.sh login shows its messages
when you open the app.

**Is it free? Do I need an account?**
Yes, it's free, and no account is needed. ntf-ai.app keeps messages for 12 hours. Push notifications
carry no message text; the app fetches each message from the server over TLS.

## Using the app

Setup guides, support and the privacy policy live at **[ntf-ai.app](https://ntf-ai.app/?ref=gh-docs)**:

- [Quick start](https://ntf-ai.app/?ref=gh-docs#qs)
- [Run your own server](https://ntf-ai.app/docs/self-hosting?ref=gh-docs)
- [Move from ntfy.sh or the official app](https://ntf-ai.app/docs/migrate?ref=gh-docs)
- [Support](https://ntf-ai.app/docs/support?ref=gh-docs)
- [Privacy Policy](https://ntf-ai.app/docs/privacy?ref=gh-docs) · [License agreement](https://ntf-ai.app/docs/eula?ref=gh-docs)

## Development notes

- [Getting started with development](GETTING_STARTED.md)
- [Feature parity with upstream](FEATURE_PARITY.md)
- [Technical limitations](TECHNICAL_LIMITATIONS.md)

Licensed under the PolyForm Shield License 1.0.0 from 1.33 (see `LICENSE` and `LICENSING.md` in the repository; earlier versions keep the GPL-3.0 or MIT license they were published under). Based on ntfy-ios, MIT License; original credit to
[@Copephobia](https://github.com/Copephobia) and [Philipp C. Heckel](https://heckel.io).
