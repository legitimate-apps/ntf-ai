# Changelog

User-facing release notes for **notif** (named NTF-AI from 1.26 to 1.37, and NTFY me - Next Gen before that). These are the notes that go
into the App Store "What's New" field. Engineering detail and upstream tracking live in
`CHANGES-vs-upstream.md`.

## 1.50.0

- Fixed: words you were typing or dictating under a message went away when the message updated or the agent confirmed your last reply. The field stays as it is now, and unsent words are still there when you come back to the message.
- Urgent messages can have a sound of their own. Settings > Notifications > Sounds has one choice for messages, one for high priority and one for maximum. High follows messages and maximum follows high until you choose (ntfy issues 1441 and 1317).
- A topic can have its own three, under Notification sound in its settings. A sound you chose for a topic before stays its sound for messages.
- Nine new sounds: Marimba, Glass bell, Doorbell, Wooden tap and Rising notes, and four alarms that ring for about 25 seconds: Alarm clock, Siren, Rising alarm and Alarm bell. In Silent Mode they stay silent, like any notification.
- A tap on a sound plays it, a second tap stops it. The system's own sound can be chosen for one topic too.
- Settings has a new page, Support notif, for a one-time tip. It unlocks nothing. The Inbox mentions it once, to people who have used notif for a while.

## 1.49.2

- Fixed: a link in a message without a title couldn't be tapped when the message was short or the link was in its first line, because notif shows that line as the headline (since 1.26). It opens now, in the list and on the message's page. A link in a title opens too.
- A link in a message's text that belongs to another app, such as `ssh://`, asks "Open another app?" first, as buttons do. If nothing on the device opens a link, an email address without a mail app for example, notif says so instead of doing nothing.
- Links tapped in the Inbox or a topic follow the setting "Open web links in app", as they already did on a message's page.
- 1.49.0 and 1.49.1 were not released on their own. Everything in them is here.

## 1.49.1

- Fixed: tapping a notification whose link opens another app could leave notif not reacting to any tap until you closed and reopened it (since 1.46). The topic opens and the question "Open another app?" stays up.
- Add topic, with ntfy.sh or ntf-ai.app: "Even on normal ntfy, anyone who knows the name can read and send messages, so make it hard to guess."

## 1.49.0

- Share up to 10 photos or files at once from Photos, Files or a topic. The first carries your message and the rest arrive quietly. If one fails, tap Send again to send only what’s left.
- On a busy topic, choose High and maximum or Maximum only under Mute topic. Other messages still arrive without sound or a banner.
- On a Mac, pictures shared from the Finder keep their file names.
- Connect an AI by scanning. In a topic with a password, Connect an AI or app gives you a message for your AI. It answers with a code and a link: scan the code or tap the link, check the name and the topic, and tap Connect. The topic's address, password and key go over encrypted, and nothing has to be copied. Needs `ntf` 0.10.0, which the message installs.
- With no topics yet, notif opens on a free account first, with Sign in and the ways that need no account under it. After you sign up you land in your first private topic.
- Add server asks "No server yet?" and offers the free account or your own server: a message for your AI, or the Docker command, the login and the address to do it yourself.
- When an agent's message lets you reply, you can write back as often as you like. The box empties once a reply went out, and what you sent last stays above it with the agent's confirmation.
- Fixed: after an iPhone restarted, notifications that came before you first unlocked it ignored quiet hours and muted topics, because the part of notif that prepares them stopped when it couldn't read its data yet.
- Fixed: servers with the same address and topic name share one wake-up address on ntfy.sh, so a home server such as http://192.168.1.10 could get alerts for a stranger's messages (ntfy issue 2275). When your server says it doesn't have the message, the notification makes no sound, says why, and only the newest one stays. That also holds when the server answers slowly, for example over a VPN.
- Fixed: iOS sometimes closed notif in the background while it was telling a server which messages you had read. Those reads are now sent only while iOS gives notif time for it.
- Fixed: a reminder an agent sent in the same moment as your answer brought the question back to Waiting on you.
- Fixed: bold or italic text next to some emoji, such as **⚠️**, lost its style or gave it to the wrong characters.
- The filled buttons in "Open another app?" and "Couldn't open this link" are easier to read in dark mode.
- The account sheet that opens by itself has "Don't show again". Without it, the sheet comes back once, a month later. On iPad and Mac its margins are even.
- A link in a message that would install an app from outside the App Store, or open a file, is plain text and can't be tapped. Buttons with such a link were already left out.
- In a message's title, a link written as `[text](address)` works only for web, mail, phone and message addresses, as it already did in its text.
- 1.48.0 was not released on its own. Everything in it is here.

## 1.47.0

- Fixed: the Inbox didn't scroll when your swipe started on an answer button such as Approve or Reject.
- Fixed: the number on the Inbox and on the app icon didn't count messages the app loaded itself, for example when you opened it, until something else changed.
- Fixed: notif could stop responding while it set up notifications for many topics at once.
- Notification status is also under Settings > Notifications, and its headline says when quiet hours are on.
- Add topic no longer says you're already subscribed to the topic it is adding, and it closes even if the system is slow to say whether notifications are allowed.
- When a server says it has too many requests, a notification tries again for a few seconds before it says to open the app.
- The line that says a server can't be reached calls our server ntf-ai.app.
- At the largest text sizes, Waiting on you has a line to itself, so its words don't break in the middle.
- Notification status shows when you’re offline, which topics are still being set up and what’s keeping alerts quiet. Send a test to check whether a notification reaches this device.
- Cancelling a swipe to unsubscribe, sign out or revoke a key keeps the row in place.
- Cancel is easier to read when you delete a topic group. On a keyboard, Return cancels on iPhone and iPad, and Escape cancels on the Mac.
- If a server is unreachable, click or tap Retry at the top of the Inbox to check again.
- When a question expires, the answer field and buttons go away, even if you're halfway through an answer. Links still work.
- Low and minimum priority messages have one or two downward arrows. Answer choices are easier to see in dark mode.
- Tap Instant banners in Topic settings to open Notifications. When you write a message, the names of the options stay visible as you type.
- A checkmark shows which server new topics use. Choose Use for new topics on another server to change it.
- In Topic settings, the Name field starts empty when you haven't named the topic, with its address as the hint, so typing a name replaces it instead of adding to the address.
- When a server answers a send without confirming it, as a Wi-Fi login page or a proxy can, notif says the message may still have been sent and to look for it before sending again, instead of "The server refused the message (HTTP ?)".
- The Add topic title fits on smaller iPhones in German, Spanish, French, Italian and Dutch.
- Settings > Notifications puts the three agent switches together under Agents.
- A downloaded file shows a small preview of itself in the message, such as the first page of a PDF, so a report and a log look different at a glance.
- Switching between light and dark while notif is open no longer leaves the open topic, search result or selected message on a light background with white text. It changes with the rest of the screen.
- Sharing a photo or file to notif, or attaching one to a message, shows the photo itself or the file's first page before you send it.
- Cancel in the share sheet closes it right away unless you changed something.
- The share sheet lists your topics in the same order as the Topics screen, and adds the server where two topics share a name.

## 1.46.0

- A message button whose link notif never opens, such as a `file:` link, used to be left out without a word. The message now says so where the button would be.
- A topic you delete right after adding it can't keep sending notifications any more, even if its push subscription was still on its way.
- With topics sorted by recent activity, a message arriving no longer closes or moves the Unsubscribe question you have open. The topics keep their places until you answer it.
- On an iPad, making notif's window wide enough for two columns keeps the topic you had open, now in the right-hand pane.
- With a keyboard, Return answers Open on "Open another app?" and OK on "Couldn't open this link", and cancels "Delete group?".
- Switching the Topics screen to Chips while scrolled down brings the chips into view.
- Add topic puts the cursor in the topic name field, unless a link or QR code already filled it in.
- After you go back from a topic, its row's grey fades out the way other lists do.

## 1.45.0

- Put topics in groups, like Home Assistant or Shopify, and choose how the Topics screen shows them: Sections, which fold and show how many messages are unread; Chips, which filter the list; or None, the plain list. Touch and hold a topic (right-click on a Mac) and choose Move to group to start, or go to Settings > Display > Edit groups. Groups stay on this device.
- A topic can stay in the app and never notify: Mute topic > Keep in the app only. Nothing reaches Notification Center for it, not even quietly. Its messages are fetched when you open notif and show in the topic and in Search. The choice is per device.
- A message's button can now open another app, like a Home Assistant dashboard (`homeassistant://`). notif asks first and shows the full link; choose Always for this topic to open that app's links from it without asking. Topic settings lists those apps so you can take one back. Links that could run code or change settings still never open.
- Adding a topic opens the topic. Connect an AI or app no longer comes up by itself after Subscribe; it's one of four choices in the empty topic, next to Send a test, Copy the address and Copy a command. Send a test sends one plain message. The test approval is in the topic's menu.
- Setting up notif speaks to servers, scripts and homes as much as to AI: the first test asks about a garage door, and after it you add your ntfy topics or connect an AI or app.
- In a long list of topics, opening one with new messages far down the list could close its page right away. It stays open now.

## 1.44.0

- Sign in to your notif account on another device and every topic you follow is there, on any server: ntf-ai.app, ntfy.sh or your own. Logins for other servers stay on each device, and a topic whose server needs one says so, with a button to sign in.
- Messages sent in the same second now show in the order your server lists them. They used to come out shuffled. ntfy.sh itself can store a quick burst out of order, and notif shows it the same way.

## 1.43.0

- On a Mac, Inbox, Topics, Settings and Search are back to one column. iPad keeps the two panes from 1.41.
- Coming back to the app and scrolling the Inbox take much less work, most noticeably on a Mac with many topics. Each check for new messages used to redraw every message on screen, even when nothing was new.

## 1.42.0

- Deleted a message by mistake? Undo appears for six seconds, in Inbox, a topic and Search. It brings back everything you deleted in one go, with its photos and files. On a Mac or a keyboard, Command-Z does it too.
- An agent can check that its question or message reached your phone. It learns when the message arrived, not whether you saw it. Turn it off in Settings > Notifications > Tell agents a message arrived. Needs `ntf` 0.9.0.
- Waiting for your approval with `ntf hook`, an agent pings you once more after 10 minutes, with the same Approve and Deny. Turn off Agent reminders to stop that.
- When Claude Code asks you one question with choices, `ntf hook` puts the choices on your phone: tap one, or write your own answer. Needs `ntf` 0.9.0 and an encrypted topic.
- An encrypted topic with no messages yet shows the `ntf` command, which encrypts. It used to show curl commands, which send in the clear.
- If a topic or message is removed while you have it open, its page closes. It used to stay open and blank.
- On iPad with large text, the account sheet grows with its words, so its buttons no longer cover the last lines.

## 1.41.0

- With no topics yet, the Inbox and Topics show three ways to start: add your ntfy topics, connect an AI or app, or send yourself a test.
- Send myself a test sends a real notification ten seconds later, so you can lock the screen and try Approve and Decline. The app then says whether it arrived, and if notifications are off it takes you to the setting.
- Connect an AI or app is now three steps: copy the message, paste it into your AI, and the page tells you when its first message arrives. The message asks the AI to say hello. It's the same page after you add a topic and in the topic's menu.
- On an encrypted topic, that message teaches the AI the `ntf` command, which encrypts. It used to give a curl command, which sends in the clear. Copy password is next to it, and the page says if a message arrives that isn't encrypted or has another password.
- With a notif account, Connect an AI or app and Share topic no longer say an ordinary topic needs a login.
- After you answer a question from the Lock Screen, the agent's confirmation always shows there. When it came in the same second as your answer, a note saying "Notification state synchronized" could take its place.
- A question's answers now sit right under it instead of at the bottom of the screen. A long message keeps them pinned at the bottom.
- Questions that ask for a choice, a date, a number or a form show one Send. Tap Write a reply instead to answer in your own words, and Choose an answer instead to go back; what you entered stays. If the AI replaces the question, you start on the new one with nothing filled in.
- On a small iPhone or with large text, a question that asks for a date and a time shows its whole row.
- In Waiting on you, the question itself is in full-strength text. The "agent" tag no longer shows on messages.
- Invitations in the Topics list show the whole topic name and address, with Join and Dismiss underneath.
- Join and Dismiss go one under the other when large text leaves no room for both words on a line.
- "Not encrypted", "Joined" and error messages use darker text in light mode and are easier to read in both modes.
- On iPad and Mac, the list and what you open from it sit side by side in Inbox, Topics, Settings and Search. Up and Down move through your messages, and Command-Delete deletes the open one.
- On a Mac, Approve, Decline and the buttons in the account sheets light up under the pointer. On iPad, answer buttons do too.
- Settings has a Servers page: every server you use is on one line, and opening one shows its sign-in, instant notifications, custom headers and topics. Make it the default or remove it there.
- Add server asks for an address, checks it, and asks you to sign in only if the server needs it. It then offers the topics saved on that server and shows the one line a self-hosted server needs for instant notifications. With a wrong password it says so and saves nothing. If a proxy such as Cloudflare Access answers first, you can enter its custom headers right there.
- In Add topic, you pick the server from a list. "Send messages to" shows the full address your app or script posts to; tap it to copy.
- Allowed topics and custom headers show ntf-ai.app instead of its older address.
- Settings fits one screen: each row shows its current value and opens its own page. A line at the top appears only when something stops notifications, with the button that fixes it.
- Notification status and Diagnostic reports are in Settings > Help and feedback.
- Use buttons without unlocking asks you to confirm before it turns on.
- Quiet hours reads at a glance: start and end time, one row of days, and the messages and topics allowed through.
- Write a message opens with the message field and the photo and file buttons; tags, priority, links and delay are under Options. notif asks the server for its size limit only when you attach something, and says so if the server takes no files.
- A new password says what's wrong with it in red, and only once it's really wrong.
- On iPhone and iPad, Save, Send, Continue and Subscribe stay readable before you've filled in what they need. On iOS 26 and later, and on a Mac, they turn green with white words once you can tap them.
- On iOS 18 and earlier in light mode, Send in Write a message was white on white. It's readable again.
- In Topics, VoiceOver says "Waiting on you", "Urgent" or "High priority" where it used to read out the name of the icon.
- Topic settings: one page for a topic's name, icon, mute, sound, quiet alert, pin, layout, sending address and encryption. The topic's menu and the menu on its row in Topics are shorter and open it. The name starts as the one you see, so you can edit it instead of typing it again.
- "Clear all notifications" in a topic's menu is now "Delete all messages", which is what it does.
- The encryption page shows whether a topic is encrypted, sets a password in one step, and has the commands an `ntf`, Node or Python sender needs, with a token line where the server asks for one.
- Search remembers your last five searches and marks the words it found.
- With no topics yet, a Scan QR code button sits at the top of the Inbox and Topics.
- Each topic's letters have a colour of their own, the same on all your devices.
- The Topics tab has a # icon, so it no longer looks like the Inbox tab. What's new gives each change its own title.
- After some crashes or freezes, saving the report could make notif close again the next time it opened, and the report was lost. Now it's saved in Diagnostic reports.

## 1.40.0

- notif accounts: free, with no email. Tap the account button at the top of the Inbox or Topics to make one, then sign in on your other devices and your topics are there too.
- Private topics belong to your account. Only you and the agents you give a key can use them. Messages notif sends there are encrypted before they leave your device, so the server can't read them, and the topic's encryption password is kept in your account, sealed with your own password, so every device you sign in on can read them. A message an agent sends without that password isn't encrypted, and notif marks it Not encrypted.
- Agent keys: give each agent its own key on the Account page, choose how long it lasts, and revoke it any time. On ntf-ai.app a key can send and receive messages and nothing else, so it can't change your password or make other keys.
- A recovery code resets a forgotten password. Resetting signs your other devices out and revokes every agent key.
- The Account page lists the devices signed in to your account, and you can sign any of them out from there.
- Invitations: an agent can invite you to a new topic. Join or dismiss it from the notification, the card in the Inbox, or the message's menu (right-click on a Mac). What you choose on one device shows on your others.
- Deleting your account removes it from the server. Your other signed-in devices remove its private topics the next time they connect.
- notif accounts are on ntf-ai.app. The login for your own ntfy server stays where it was, under Users in Settings.
- Pressing a button on a message in the app, such as a link or a request button, now marks the message read, as pressing it on the notification already did.
- If too many accounts were made from your network, sign-up now says so and that another network works. If the connection dropped during the last one allowed, tapping Create account again still finishes it.
- On a Mac, Join, Dismiss and the app's other answer-style buttons highlight under the pointer.
- In the Activity menu, Delete all removes every message in Activity from this device. Messages in muted topics stay where they are.
- A topic you mute leaves Activity right away, and its messages come back when you resume it. Before, the list kept them until you reopened the app.

## 1.39.0

- Compact layout and the other switches inside menus work again on iOS 26 and 27. Thanks to jamokoo (#115)
- The Search tab shows its search field again on iOS 27, and Select messages selects messages again.
- Messages you read now show as read on your other devices every time, including after Mark all read (#134).
- Long press a QR code in a notification image to open, copy or share its link.
- Answers you type to an agent's question from the Lock Screen reach the agent as answers, the same as answers from inside the app.
- A topic no longer stays on "Can't reach the server" once its messages arrive again.
- New topics get instant banners again after the relay's device limit ends. Before, they could wait weeks.
- Busy topics with thousands of messages save without freezing the app, and iOS is less likely to stop notif in the background.
- Add topic takes a pasted topic address, and a topic you already have skips the agent step.
- On a Mac: copied text pastes into other apps, keyboard shortcuts work, and Quick Look opens one window.
- Fixes for delivery, self-hosted servers, Markdown and the notification extension, found by a bug hunt with a test for each.
- A new topic's first button sends a test approval: it arrives as a notification with Approve and Decline, and tapping one shows the agent got your answer.
- On iPad and Mac, the Inbox, Topics and Search titles and buttons line up with the list, and the Inbox unread badge no longer covers the word Inbox.
- Notification status no longer warns about the relay's device limit for a self-hosted server that already wakes your device on its own, and the self-hosted wake-up checks are one row instead of one per topic.
- The "✅" a notification button leaves behind now goes away by itself once the agent confirms or follows up on that message. If nothing confirms it, the ✅ stays as before, and a "⚠️ failed" always stays. Thanks to MoonCaves (#137)
- An agent's question shows its title on the Lock Screen, as the first line under the agent's name. Before, only the agent's name and the message showed.
- "Notification state synchronized" receipts now say notif, and old ones clear away when the next notification arrives instead of piling up until you open the app.
- A pinch on an Apple Watch can no longer approve an agent's request by accident: buttons that send an answer are now red and never the one Double Tap presses.
- When an agent that usually confirms your answers hasn't confirmed one after a minute, the question says so, so you can check before answering again. Answers from a banner, the Lock Screen or a Watch get a quiet notification too.

## 1.38.0

- NTF-AI is now called notif. Your topics, messages and settings stay as they are.
- After Mark all read or Clear all, tapping the Undo bar no longer opens the message behind it.

## 1.37.0

- On macOS 27, new installs show as NTF-AI in Finder and Spotlight. If yours still says “ntfy”, move it to the Trash and install it again; your topics and messages stay.
- Setup tips for your own server now name the built-in server ntf-ai.app.

## 1.36.0

- Give a topic its own icon: choose Topic icon in its menu and pick a photo, a file, an emoji or an image from a web address.
- Markdown files attached to a message open formatted. Switch to Raw to see the text as it was sent.
- Code blocks show in color, and diffs mark added and removed lines.

## 1.35.0

- Tap the envelope at the top of the Inbox to mark everything read. Undo brings it back for 6 seconds, and the Activity menu and Shift-Command-U share the same Undo.
- VoiceOver no longer reads “Not needed” twice on a question.

## 1.34.0

- Messages written in Markdown show headings, lists, tables, quotes and code blocks, with a Copy button on each code block. Pictures in them load only when you tap them, so opening a message doesn't contact other image servers.
- Notification banners and list previews show Markdown messages as plain, readable text.
- Each topic in Topics shows how many unread messages it has.
- Turn on Compact layout in a topic's menu to see more messages at once, with a small thumbnail for pictures.
- The message list no longer jumps while you scroll.

## 1.33.0

- Clear all in Waiting on you no longer freezes the app on a Mac. The question now appears inside the app, and Escape cancels it.
- An agent's request with a time limit closes on time on every device, even one that missed the agent's update. Its buttons go and it leaves Waiting on you.
- Clearing a question from Waiting on you clears it on your other devices too, and tells the agent it was dismissed.
- On a Mac, NTF-AI now catches up when you come back to it and every few minutes while it's open. Refresh (Command-R) checks every topic now.
- The Inbox tab and app icon show the same unread count, including muted topics. The Waiting on you header still counts open questions.
- Use Mark all read in the Inbox’s Activity menu to clear unread messages across all your topics at once.

## 1.32.0

- Pictures from your agents show right in the notification and in the list.
- Photos you send go as JPEG, which agents can read. Your location isn't sent.
- Clear all in Waiting on you asks before it clears.

## 1.31.0

- The app's own server is now called ntf-ai.app. ntfy-me.com is the same server, so your existing topics keep working.
- If your own ntfy server isn't sending wake-ups, Notification status shows the server setting that fixes it. If you can't change the server, you can let ntf-ai.app watch its public topics instead. It stays off unless you turn it on for that server.

## 1.30.0

- Public ntfy.sh topics can get instant banners even with ntfy.sh credentials saved. For topics that require a login, open the app or refresh to see new messages.
- Public topics added as http://ntfy.sh or www.ntfy.sh can get instant banners too.
- Notification status shows the banner problems it can find for each topic, including a self-hosted server that may not be forwarding wake-ups.
- Background wake-ups can renew instant banners. If banners stop, open NTF-AI to refresh push setup.

## 1.29.0

- Topics on ntfy.sh now get instant banners: ntfy-me.com watches them and wakes your device when a message arrives.
- Your own ntfy server gets instant banners with its usual setting, upstream-base-url: https://ntfy.sh, so the official ntfy app keeps working too.
- You can turn this off anytime in Settings.

## 1.28.0

- Clear all empties Waiting on you at once: touch and hold its header. Undo brings it back.
- Only questions from agents wait on you. Messages with plain buttons, like a smart-home alert, stay in Activity.
- Waiting on you lists the newest question first.
- Plain buttons can be tapped again, and an answered question shows the answer you chose.
- Share a topic, a message or a file, or copy a topic's curl or ntf command.
- Send feedback from Settings, or shake your device to open the form.
- New setting: Use buttons without unlocking lets you answer from the lock screen.

## 1.27.0

- Agents can ask for a choice, a number, a date, some text or a short form, and you answer right in the app.
- See which agent is asking, with its name and picture in the app and in notifications.
- Questions with a deadline show the time left, and an agent can withdraw a question it no longer needs.
- Agent reminders: an unanswered question can alert you again, or remind you silently.
- Answer buttons are easier to read in light and dark mode.

## 1.26.0

- The app is now NTF-AI. Same app, same topics, same settings.
- Inbox lists the questions agents ask you under Waiting on you, and everything else under Activity.
- Answer an agent from the notification with a button or a typed reply. A blue tick shows the agent got it.
- Connect an agent shows how to link an agent or a script to a topic.
- Denser message lists: long messages fold to six lines, and row actions are in the long-press menu.
- A new emerald look and app icon.

## 1.24.0

- Read stored topic messages from Shortcuts with a limit and date filter. The action reads local history without fetching or marking messages read.
- Show the subscription date and time in Topic details. Dates for subscriptions created before this version are unknown.
- Show iOS settings that hide or delay alerts in Notification status, including alert destinations, sounds, Scheduled Summary, Background App Refresh and Low Power Mode. These checks do not diagnose server configuration.
- Fetch messages missed by dropped pushes on the next poll while they remain in the server cache. A newer push no longer skips earlier messages.
- Choose and import topics saved in a signed-in server account from Add subscription. Later changes to the account are not synchronized.
- Explain proxy or security-check HTTP 403 responses and point to Custom HTTP headers. Normalize server URLs in Add user and explain why Save is disabled.
- Reduce repeat alerts when iOS cuts the notification extension short by recording a pushed alert before slow presentation steps.
- Keep ordinary words wrapping normally beside long URLs and preserve the full destination of very long message links.
- Resize inline and fenced Markdown code when the system text size changes while the app is open.

## 1.23.0

- Schedule quiet hours on chosen days, with exceptions for priority 5 and selected topics. Messages stay in history and Notification Center.
- Run HTTP notification buttons without opening the app on iPhone and iPad. Unlocking is still required.
- Send messages to subscribed topics from Shortcuts and Siri, with an optional title, priority, tags and click URL.
- Use Alert if quiet to receive one local alert when a topic receives no messages for a chosen time. An alert can also mean the phone is offline or not receiving messages.
- Provision a default server and topics on managed devices through MDM app configuration.
- Hide server addresses in the topic list from Settings. Topics with matching names keep their addresses so they remain distinguishable.
- Leave Use another server blank to use the configured default server. The field shows which server it will use.
- Retry catch-up for unreachable topics when the network returns while the app is open.
- Render fenced Markdown code blocks in selectable monospace text, preserving line breaks and indentation. Long lines wrap.
- Choose to open message web links in the app from Settings. The option is off by default.
- Fix silent fallback notifications when a protected or poll-only topic's message cannot be fetched, including refused sign-in, server or network errors and timeouts. The fallback uses the topic's sound when known; mute and quiet hours still apply.
- Fix Unsubscribe leaving the topic in place on iPhone and iPad. Since 1.22, the app kept the topic when the system reported a saved setting as not synchronized, although it was saved.
- Use "tópico" consistently for topics in Spanish.

## 1.22.0

- Choose a notification sound per topic: Default, three built-in tones or an audio file imported from Files. Imported audio uses the first 29 seconds and can be removed.
- Retry failed topic unsubscriptions for up to 30 days so removed topics stop sending notifications.
- View and share on-device crash, hang and other diagnostic reports from Settings > About. Reports are never uploaded.

## 1.21.0

- Send messages from a topic screen, with an optional title, priority, tags and one attachment.
- Share links, text, photos and files to subscribed topics from other apps.
- Stop repeat alerts for messages already shown by the app or notification extension.
- Explain refused sign-ins in failed push notifications and on the topic screen, with a Check server user button.

## 1.20.0

- Message images no longer disappear from the app after appearing in a notification.
- The app and its notifications now support Spanish, Italian, Polish, Dutch and French, following
  your phone's language.

## 1.19.0

- The app and its notifications now follow your phone's language when it is German.
- Sign in to a server with an access token instead of a username and password. Choose the sign-in
  method when adding a topic, signing in again, or editing an account in Settings.
- Mute a topic for a while or until you turn it back on. Messages still arrive quietly in
  Notification Center and stay in history, with no sound or banner. The topic shows when the mute
  ends.
- Show a topic's QR code to share its address. Scan a code from Add subscription to fill in a new
  topic, ready for you to tap Subscribe, or to open a topic you already follow.
- Base64-encoded text messages now show their decoded text. Binary data and unsupported or invalid
  encodings show a short explanation instead of unreadable content.
- VoiceOver gives controls, priorities and attachments clearer names, and can open downloaded
  images.

## 1.18.0

- Open ntfy-me.com topic links in the app. A topic you already follow opens its messages; a new
  topic has its server and name filled in, ready for you to tap Subscribe.
- Tapping a notification opens its topic right away, even when the topic is further down your
  list.
- Marking a topic read can update your other devices with fewer requests on ntfy-me.com and
  self-hosted servers that support it.
- A server limit on sending no longer pauses message refreshes.
- For self-hosted HTTPS topics, Settings → Notification status can check whether ntfy-me.com
  receives forwarded wake-ups. It asks before sending one visible test message. This checks
  forwarding, not delivery to your phone.

## 1.17.0

- When notifications can't arrive, the app says so. The topic list shows a banner when notifications
  are turned off for the app, and a topic that can't refresh says why: the server can't be reached,
  sign-in failed, or the server is limiting requests. Settings → Notification status checks this
  phone's push setup and has a Repair button.
- If a notification arrives before its message can be loaded, the banner says "New message on <topic>.
  Open the app to load it." instead of an empty alert.
- Priority 4 and 5 messages are now delivered as Time Sensitive, so they break through Focus and the
  Notification Summary (when Time Sensitive notifications are allowed in iOS and your Focus settings).
  They still follow the silent switch.
- Settings → Urgent alerts shows whether iOS currently allows Time Sensitive notifications, with a
  button to iOS Settings when it doesn't. The Critical Alerts switch is gone: iOS critical alerts need
  Apple's approval, which this app doesn't have, so the switch never worked.
- Swipe a message to mark it read or unread. Long-press a topic to pin it, mark it read or unsubscribe;
  a topic's ••• menu can pin it too. The topic list's swipe button now says Unsubscribe.
- Settings → Notification history sets how long notifications are kept on this phone, with the same
  choices as ntfy for Android. If you already used the app, it keeps everything until you choose a
  limit; a new install keeps 30 days. Shortening it asks before deleting anything.
- Topics with long histories open on their newest messages and load older ones as you scroll, and
  each topic can be searched across its whole history.
- Notification buttons can copy a value, such as a code, to the clipboard, and the app confirms with
  "Copied to Clipboard".
- A new topic has a "Send a test notification" button, so you can see a notification arrive without a
  computer. It uses normal priority, so the first test shows a banner.
- Marking a busy topic as read sends its updates to the server a few at a time and backs off when the
  server is busy, instead of hundreds of requests at once.
- After an update, a short "What's new" sheet lists what changed since the version you last used.
- The app may ask for an App Store rating once per version, only after notifications have been arriving
  for a few days.
- Login editor: a failed save keeps the editor open, deleting a login asks first, and you're warned
  when a login would be sent over plain HTTP.
- Readable at the largest text sizes: Settings shows each value under its title, and the Add
  subscription sheet puts Random below the topic field. Secondary text has better contrast in dark mode.
- Privacy manifests for the app and its notification extension.

## 1.16.0

- Adding a topic on ntfy.sh now says plainly that ntfy.sh topics get no instant banners in this
  app (messages appear when you open it or refresh) and points to moving the topic to ntfy-me.com.
  It used to suggest editing a server config that ntfy.sh users don't control.
- Adding a topic on ntfy-me.com now reminds you that your scripts must send to ntfy-me.com, since the
  same topic name on ntfy.sh is a different topic.
- The self-hosting hint now explains that pointing your server's upstream at ntfy-me.com stops instant
  delivery to the official ntfy iOS app on that server, and the setup and migration guide links in
  these hints can be tapped.
- Reading or dismissing notifications on a self-hosted topic now requests a silent wake for your
  other devices, so they can clear those notifications in the background. Background delivery is
  best effort; opening the app still catches up when a wake is delayed.
- Settings → About → Licenses lists the open-source licenses the app is built on.
- On a Mac, notification buttons such as Approve now work from the banner. macOS sometimes handed the
  tap to the app's notification extension instead of the app, and the tap was lost or waited for the
  next notification. The extension now steps aside a second after showing a banner, so the tap goes
  straight to the app.
- A double tap on an action button sends the request once. A request the server turns away for
  being busy (rate limit) is retried, and a failed repeat no longer replaces the success message.

## 1.15.0

- Topics that were set up on the old built-in server now move to ntfy-me.com automatically, so they
  start receiving notifications again. Topics on a server you have signed in to are left as they are.
  A one-time notice lists the moved topics and the address to send to now.
- **End-to-end encrypted topics.** Give a topic a password and messages sent with it are encrypted
  in transit and on the server; the server, Google and Apple see only ciphertext. Once they arrive
  they are stored readable on this device, like any other notification. The app shows ready-to-copy
  Node.js and Python senders for the topic, and "Send test notification" sends an encrypted test.
  Messages that arrive before you set the password show as "Encrypted message" and open once you do.
- **Easier first topic.** Tap Random for a hard-to-guess topic name, and see the address to send to
  before you subscribe. A new topic opens straight away with ready-to-copy `curl` commands (plain, and
  with a title and high priority) and its full `https://` publish URL; "Copy publish URL" is also in the
  topic menu. On a server you have signed in to, the commands use your user name and curl asks for the
  password, so it is never in the copied text.
- **Notification permission is asked at the right time.** The app no longer asks on first launch.
  After you add your first topic, a short screen explains why, then iOS asks. "Not now" is remembered.
- **Messages show up while a topic is open**, even without notification permission. The open topic
  checks for new messages every 10 seconds and when you return to the app, and pull to refresh now
  works on an empty topic.
- Help links now point to the quick start at ntfy-me.com; the ntfy documentation is still in Settings
  as the full reference.

## 1.14.0

- **New default server: ntfy-me.com.** The app now works out of the box: new topics use ntfy-me.com,
  a free public ntfy server run by the app's publisher. It is not affiliated with
  ntfy.sh or the ntfy project. Any ntfy server still works — change it in Settings or per topic.
- **Push notifications carry no message text.** Google and Apple see only the topic name and a message
  ID; the app fetches the message itself from the server over an encrypted connection.
- **Self-hosting?** Add `upstream-base-url: "https://ntfy-me.com"` to your server config to get
  instant push in this app.
- Existing subscriptions are moved to the right push channels automatically on first launch after the
  update.
- Updated Privacy Policy: ntfy-me.com keeps messages for 12 hours and attachments for 3 hours, and uses
  IP addresses for rate limiting.
