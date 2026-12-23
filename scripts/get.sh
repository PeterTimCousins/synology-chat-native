#!/bin/bash
# Installs the latest release of Chat Native, or updates to it:
#   curl -fsSL https://raw.githubusercontent.com/PeterTimCousins/synology-chat-native/main/scripts/get.sh | bash
# Nothing here needs an administrator. Settings and drafts are left as they are.
set -euo pipefail

# In a function, so that a download that is cut short runs nothing.
main() {
  local url="${CHAT_NATIVE_ARCHIVE_URL:-https://github.com/PeterTimCousins/synology-chat-native/releases/latest/download/Chat-Native.zip}"
  local folder="${CHAT_NATIVE_FOLDER:-$HOME/Applications}"
  # Update a copy that is already in the main Applications folder, instead of adding a second one.
  if [[ -z "${CHAT_NATIVE_FOLDER:-}" && ! -e "$folder/Chat Native.app" && -e "/Applications/Chat Native.app" ]]; then
    folder="/Applications"
  fi
  local app="$folder/Chat Native.app"

  [[ "$(uname -s)" == Darwin ]] || { echo "Chat Native requires macOS." >&2; exit 1; }
  [[ "$(sw_vers -productVersion | cut -d. -f1)" -ge 13 ]] || { echo "Chat Native requires macOS 13 or newer." >&2; exit 1; }
  [[ "$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" == 1 ]] || { echo "Chat Native requires a Mac with Apple silicon." >&2; exit 1; }
  if pgrep -qU "$(id -u)" -f "^$app/Contents/MacOS/"; then
    echo "Chat Native is open. Quit it, then run this again." >&2
    exit 1
  fi

  mkdir -p "$folder"
  # Beside the app, so that putting it in place is one step.
  work=$(mktemp -d "$folder/.chat-native.XXXXXX")
  trap 'rm -rf -- "$work"' EXIT

  echo "Downloading Chat Native"
  curl -fL --progress-bar "$url" -o "$work/app.zip"
  /usr/bin/ditto -x -k "$work/app.zip" "$work/new"
  /usr/bin/codesign --verify --deep --strict "$work/new/Chat Native.app"

  if [[ -e "$app" ]]; then
    mv "$app" "$work/previous.app"
  fi
  if ! mv "$work/new/Chat Native.app" "$app"; then
    [[ ! -e "$work/previous.app" ]] || mv "$work/previous.app" "$app"
    exit 1
  fi
  echo "Installed $app"

  [[ -n "${CHAT_NATIVE_DO_NOT_OPEN:-}" ]] || open "$app"
}

main "$@"
