#!/usr/bin/env bash
# Makes build/Chat-Native.zip, the file that goes with a release on GitHub and that scripts/get.sh installs.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ARCHIVE="$ROOT/build/Chat-Native.zip"
# The Command Line Tools can bring an older compiler than Xcode, so prefer the one the tests ran with.
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer; fi

"$ROOT/scripts/package-api-app.sh" --candidate
WORK="$(mktemp -d "$ROOT/build/release.XXXXXX")"
trap 'rm -rf -- "$WORK"' EXIT
/usr/bin/ditto --norsrc --noextattr "$ROOT/build/candidates/Synology Chat Native API.app" "$WORK/Chat Native.app"
/usr/bin/codesign --verify --deep --strict "$WORK/Chat Native.app"
# Nobody's folder or account name belongs in a public download.
if grep -rqaF -- "$HOME" "$WORK/Chat Native.app"; then echo "The app contains the path of your home folder." >&2; exit 1; fi

/usr/bin/ditto -c -k --keepParent --norsrc --noextattr "$WORK/Chat Native.app" "$WORK/Chat-Native.zip"
mv -f "$WORK/Chat-Native.zip" "$ARCHIVE"
echo "Made $ARCHIVE"
