#!/bin/bash
# Transcript Tab: one-line installer (no compiling, no developer tools).
#   curl -fsSL https://raw.githubusercontent.com/bcassin/fcp-transcript-tab/main/install.sh | bash
# Downloads the ready-made plugin from the latest GitHub release, checks it, and puts it in
# ~/Library/Application Support/SpliceKit/plugins/com.innerparakeet.transcript-tab/
# To remove it:  curl -fsSL https://raw.githubusercontent.com/bcassin/fcp-transcript-tab/main/install.sh | bash -s uninstall
# (To build it yourself, use tools/install-from-source.sh.)

say()  { printf '%s\n' "$*"; }
fail() { printf '\nStopped: %s\n' "$*" >&2; exit 1; }

# Everything runs from main, called on the last line, so a cut-off download does nothing.
main() {
  set -e
  local releases="https://github.com/bcassin/fcp-transcript-tab/releases"
  local id="com.innerparakeet.transcript-tab"
  local support="$HOME/Library/Application Support/SpliceKit"
  local dest="$support/plugins/$id"

  if pgrep -x "Final Cut Pro" >/dev/null 2>&1; then
    fail "Final Cut Pro is open. Quit Final Cut Pro, then run this again."
  fi

  if [ "${1:-}" = "uninstall" ]; then
    rm -rf "$dest"
    say "Transcript Tab removed. Your transcripts, speaker names and word corrections stay."
    return 0
  fi

  local major; major=$(sw_vers -productVersion | cut -d. -f1)
  [ "$major" -ge 14 ] 2>/dev/null || fail "Transcript Tab needs macOS 14 (Sonoma) or later."
  [ -d "$support" ] || [ -d "$HOME/Applications/SpliceKit" ] || \
    fail "SpliceKit was not found. Install SpliceKit first (it patches your copy of Final Cut Pro), open it once, then run this again."

  TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
  say "Downloading Transcript Tab..."
  # releases/latest redirects to releases/tag/v<version>; the zip is named after the version.
  local tag version
  tag=$(curl -fsSL -o /dev/null -w '%{url_effective}' "$releases/latest") || fail "could not reach GitHub. Check your internet connection."
  tag=${tag##*/}; version=${tag#v}
  case "$version" in ""|*[!0-9.]*) fail "could not find the latest release. Please try again later." ;; esac
  curl -fsSL -o "$TMP/plugin.zip" "$releases/download/$tag/TranscriptTab-$version.zip" || fail "could not download the plugin. Please try again."

  ditto -x -k "$TMP/plugin.zip" "$TMP/x" 2>/dev/null || fail "the download is damaged. Please try again."
  local src="$TMP/x/$id" f
  for f in TranscriptTab.dylib ctcalign plugin.json MANUAL.html; do
    [ -s "$src/$f" ] || fail "the download is incomplete. Please try again."
  done
  codesign --verify "$src/TranscriptTab.dylib" 2>/dev/null || fail "the download is damaged. Please try again."

  mkdir -p "$dest"
  for f in TranscriptTab.dylib ctcalign plugin.json MANUAL.html; do
    rm -f "$dest/$f"            # a fresh file, never written over the old one
    cp "$src/$f" "$dest/$f"
  done
  xattr -dr com.apple.quarantine "$dest" 2>/dev/null || true

  say ""
  say "Transcript Tab $version is installed."
  say "Open your SpliceKit copy of Final Cut Pro, select a clip, and click the Transcript tab in the inspector."
  say "The ? button at the bottom left of the tab opens the manual."
}

main "$@"
