# Synology Chat Native

A fast, native macOS client for Synology Chat, written in Swift with SwiftUI and AppKit.
It talks to your own Synology NAS directly and does not wrap the web client.

![The main window with made-up people](docs/main-window.png)

> **Work in progress.** There is no download yet, so you build the app yourself. Most of the
> official app's features are here, but not all have been checked on every Synology Chat version.
> This is an independent project. It is not made, endorsed or supported by Synology.

## Features

- **Messages:** channels, direct messages, threads, reactions, mentions, polls, stickers, code snippets, reminders, scheduled and forwarded messages.
- **Files:** attachments with progress and cancel, images, GIFs, PDF, audio and video in the app, and files from Synology Drive or the NAS.
- **Finding things:** message search with filters, pinned and saved messages, files and links per conversation, and a quick switcher (**⌘K**).
- **Channels:** create, join, edit, archive and close channels, and manage members, webhooks and bots.
- **On your Mac:** notifications, Dock badge, optional menu-bar icon, light and dark appearance, adjustable text size, full keyboard control.
- **Connection:** a direct HTTPS address or a QuickConnect ID, two-step sign-in, and automatic reconnect after sleep.
- **Encryption:** unlock existing keys, set up encryption, and use encrypted conversations.

## Requirements

- macOS 13 or later on an Apple silicon Mac
- Xcode with Swift 5.9 or later
- A Synology NAS that runs Synology Chat Server and has a valid HTTPS certificate

## Build and run

```sh
./scripts/package-api-app.sh
open "build/Synology Chat Native API.app"
```

The app is called **Chat Native**. Add `--candidate` to build into `build/candidates/` and leave your current copy alone.

**Signing.** The build uses an Apple Development certificate if your Mac has one. Without a certificate
the app still works, but macOS treats every rebuild as a new app, so you sign in again after each one.
Set `CHAT_NATIVE_SIGNING_IDENTITY` to choose a certificate.

## Privacy

- The app connects to your NAS, and to Synology's QuickConnect service if you use a QuickConnect ID. Link previews are fetched by your NAS. Playing a YouTube video connects to YouTube.
- **Keep me signed in on this Mac** stores your session in the macOS Keychain. The app never stores your password or verification codes. (The debug preview can read a sign-in file that you create yourself, outside this project.)
- Encryption passwords and unlocked keys are never saved or sent to the NAS.
- Untrusted HTTPS certificates are rejected.

## Keyboard

| Keys | Action |
| --- | --- |
| **⌘K** | Switch conversation |
| **⌘N** | New conversation |
| **⌘F** | Search |
| **⌘R** | Refresh |
| **Return** | Send (can be changed in Settings) |
| **Shift-Return** | New line |
| **⌘+**, **⌘−**, **⌘0** | Text size |

## Known limits

- The interface is in English only.
- Encrypted conversations are tested with made-up servers, not yet with a real NAS.
- Synology does not document all the server functions used here, so a Synology Chat update can break something.
- It has been used on one Mac and one NAS. Intel Macs are untested.

## Development

```sh
swift test                             # all tests; no NAS needed
python3 -B scripts/test-packaging.py   # packaging tests
./scripts/package-native-preview.sh    # separate preview app with debug tools
```

Tests use made-up servers and people. The debug build also contains checks that
were written for the maintainer's own server and test accounts. Do not run those against your server.

| Folder | Contents |
| --- | --- |
| `Sources/SynologyChatNative` | The app; `API/` holds the client for the Synology Chat server |
| `Tests/SynologyChatNativeTests` | Tests and made-up test data |
| `scripts` | Packaging, translation and reference tools |
| `packaging` | Icons, app information and third-party notices |
| `reference/synology-chat` | Index of the server functions the client knows |

The project began as a wrapper around the web client. That version still builds with `scripts/package-app.sh`.

## Third-party software

[Swift-Sodium and libsodium](packaging/ThirdPartyNotices.txt) are included under the ISC licence.
Synology, Synology Chat and QuickConnect are trademarks of Synology Inc.
