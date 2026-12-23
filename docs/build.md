# Build it yourself

You need a Mac with Apple silicon, macOS 13 or newer, and Xcode.

```sh
./scripts/package-api-app.sh
open "build/Synology Chat Native API.app"
```

The app is called **Chat Native**. Add `--candidate` to build into `build/candidates/` and leave your current copy alone.

## Signing

The build uses an Apple Development certificate if your Mac has one. Without a certificate the app still works, but macOS
treats every rebuild as a new app, so you sign in again after each one. Set `CHAT_NATIVE_SIGNING_IDENTITY` to choose a
certificate.

## Working on the app

```sh
swift test                             # all tests; no NAS needed
python3 -B scripts/test-packaging.py   # packaging tests
./scripts/package-native-preview.sh    # separate preview app with debug tools
./scripts/release.sh                   # build/Chat-Native.zip, the file that goes with a release
```

Tests use made-up servers and people. The debug build also contains checks that were written for the maintainer's own
server and test accounts. Do not run those against your server. The debug preview can also read a sign-in file that you
create yourself, outside this project; the released app cannot.

The pictures on the front page come from a test, so they never show real conversations:

```sh
NATIVE_EVIDENCE=/tmp/pictures swift test --filter NativeFrontPagePictureTests
```

| Folder | Contents |
| --- | --- |
| `Sources/SynologyChatNative` | The app; `API/` holds the client for the Synology Chat server |
| `Tests/SynologyChatNativeTests` | Tests and made-up test data |
| `scripts` | Packaging, release, installer and reference tools |
| `packaging` | Icons, app information and third-party notices |
| `reference/synology-chat` | Index of the server functions the client knows |

The project began as a wrapper around the web client. That version is in the Git history.
