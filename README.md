<div align="center">

<img src="packaging/NativeAppIcon.png" alt="" width="112">

# Chat Native

**A fast, native Mac app for Synology Chat.**

It talks straight to your own Synology NAS. No web page in a window,<br>
just a small Mac app that opens at once and stays out of the way.

![macOS 13 or newer](https://img.shields.io/badge/macOS-13%2B-111111?logo=apple&logoColor=white)
![Apple silicon](https://img.shields.io/badge/Apple%20silicon-111111?logo=apple&logoColor=white)
![Swift](https://img.shields.io/badge/Swift-F05138?logo=swift&logoColor=white)
[![Licence: GPL-3.0](https://img.shields.io/badge/licence-GPL--3.0-6E56CF)](LICENSE)

[Quick start](#quick-start) · [What it does](#what-it-does) · [Keyboard](#keyboard) · [Privacy](#privacy) · [Build it yourself](docs/build.md)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/window-dark.png">
  <img src="docs/images/window-light.png" alt="The main window: conversations on the left, a channel with messages, reactions and a thread on the right. The people are made up." width="900">
</picture>

</div>

> **This is an unofficial app.** It is not made, endorsed or supported by Synology. It uses the same server functions as
> the official app. Synology does not document all of them, so a Synology Chat update can break something here.

## Why use it

- **It is a real Mac app.** Written in Swift, about 17 MB, with Mac menus, shortcuts, notifications and text editing.
- **It is quick.** The window is there in about a third of a second, and the app does next to nothing while it waits.
- **It feels like the chat apps you know.** Threads open beside the conversation, drafts are kept, ⌘K jumps anywhere.
- **It keeps to your server.** There is no other account, no tracking and nothing in between.

## What it does

- **Messages:** channels, direct messages, threads, reactions, mentions, polls, stickers, code snippets, reminders,
  scheduled and forwarded messages.
- **Files:** pictures, PDF, audio and video open in the app. Send files from your Mac, Synology Drive or the NAS.
- **Finding things:** search with filters, pinned and saved messages, and the files and links of each conversation.
- **Channels:** create, join, edit, archive and close them, and manage members, webhooks and bots.
- **On your Mac:** notifications you can reply to, a Dock badge, an optional menu bar icon, light and dark.
- **Connection:** a direct HTTPS address or a QuickConnect ID, two-step sign-in, and reconnecting after sleep.
- **Encryption:** unlock your keys and use encrypted conversations.

<table>
  <tr>
    <td width="50%" valign="top">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/images/thread-dark.png">
        <img src="docs/images/thread-light.png" alt="A thread open beside its conversation, each with its own message box">
      </picture>
      <br><b>Threads beside the conversation.</b> Read and answer both without losing your place.
    </td>
    <td width="50%" valign="top">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/images/settings-dark.png">
        <img src="docs/images/settings-light.png" alt="The Settings window with five pages: General, Appearance, Notifications, Messages, and Language and time">
      </picture>
      <br><b>One place for settings.</b> Five short pages, and every change saves itself.
    </td>
  </tr>
</table>

## Quick start

You need a Mac with **Apple silicon** and **macOS 13** or newer, and a Synology NAS that runs Synology Chat Server with a
valid HTTPS certificate. Paste this into Terminal:

```bash
curl -fsSL https://raw.githubusercontent.com/PeterTimCousins/synology-chat-native/main/scripts/get.sh | bash
```

It downloads the [latest release](https://github.com/PeterTimCousins/synology-chat-native/releases/latest), puts
**Chat Native** in the Applications folder of your home folder, and opens it. You can [read the script](scripts/get.sh)
first, download the zip yourself, or [build the app from source](docs/build.md).

Then choose **Sign in to Synology Chat**, enter the address of your NAS or your QuickConnect ID, and sign in with your
usual account. Run the same command again to update. You sign in once more after an update, because the app is not
signed with a paid Apple developer account.

## Keyboard

| Keys | Action |
| --- | --- |
| **⌘K** | Switch conversation |
| **⌥↓**, **⌥↑** | Next or previous conversation |
| **⌥⇧↓**, **⌥⇧↑** | Next or previous unread conversation |
| **⌘[**, **⌘]** | Back or forward |
| **⌘N** | New conversation |
| **⌘F** | Search |
| **↑** in an empty message box | Edit your last message |
| **Return**, **Shift-Return** | Send, new line (can be changed in Settings) |
| **⌘+**, **⌘−**, **⌘0** | Text size |
| **⌘/** | Show all shortcuts |

## Privacy

- The app connects to your NAS, and to Synology's QuickConnect service if you use a QuickConnect ID. Your NAS fetches link
  previews. Playing a YouTube video connects to YouTube.
- **Keep me signed in on this Mac** keeps your session in the macOS Keychain. Your password and verification codes are
  never stored.
- Encryption passwords and unlocked keys are never saved, and never sent to the NAS.
- A server whose HTTPS certificate cannot be trusted is refused.
- A small log on your Mac helps to find out what went wrong. It lists the kind of request, its result and how long it took.
  It holds no messages, names, addresses or passwords, and the app never sends it anywhere.

## Status

Chat Native is early software. Most of the official app's features are here, but not every one has been tried on every
version of Synology Chat.

- It has been used on one Mac and one NAS.
- Encrypted conversations have been tested with made-up servers, not yet with a real NAS.
- The interface is in English only.

[Open an issue](https://github.com/PeterTimCousins/synology-chat-native/issues) if something goes wrong or is missing. **Help →
Show Log in Finder** shows the log, which you can attach.
Please leave out your NAS address, names and messages: issues are public.

## Licence

Copyright (C) 2026 the Synology Chat Native contributors.

This is free software under the [GNU General Public License, version 3](LICENSE).

- **You can** use it, change it and share it.
- **If you share a copy**, changed or not, you must pass on its source code under the same licence. So everyone who gets
  it can share it for free as well.
- It comes **without any warranty**.

This is a summary; the licence itself is what counts. It covers the code in this repository, not Synology Chat, its server
or its name. [Swift-Sodium and libsodium](packaging/ThirdPartyNotices.txt) are included under the ISC licence. Synology,
Synology Chat and QuickConnect are trademarks of Synology Inc.
