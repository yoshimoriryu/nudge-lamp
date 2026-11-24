#!/usr/bin/env bash
# Installs Nudge Lamp into ~/Applications, starts it, and adds it to your login items.
#
#   curl -fsSL https://raw.githubusercontent.com/yoshimoriryu/nudge-lamp/main/install.sh | bash
#
# Options (after `bash -s --` when piping from curl):
#   --from-source   build with Swift instead of downloading the latest release
#   --no-login      do not add Nudge Lamp to your login items
#   --uninstall     quit Nudge Lamp and remove it
set -euo pipefail

REPO="yoshimoriryu/nudge-lamp"
APP_NAME="Nudge Lamp.app"
DEST="$HOME/Applications"
# NUDGE_LAMP_ZIP_URL lets tests point the installer at a local zip (file:///path/NudgeLamp.zip).
ZIP_URL="${NUDGE_LAMP_ZIP_URL:-https://github.com/$REPO/releases/latest/download/NudgeLamp.zip}"

say() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

mode=release
login=yes
for arg in "$@"; do
  case "$arg" in
    --from-source) mode=source ;;
    --no-login) login=no ;;
    --uninstall) mode=uninstall ;;
    *) die "unknown option: $arg" ;;
  esac
done

[[ "$(uname -s)" == "Darwin" ]] || die "Nudge Lamp runs on macOS only."
macos="$(sw_vers -productVersion)"
(( ${macos%%.*} >= 15 )) || die "Nudge Lamp needs macOS 15 or later. This Mac runs $macos."

quit_running() {
  if pgrep -x NudgeLamp >/dev/null; then
    say "Quitting the running copy"
    pkill -x NudgeLamp || true
    while pgrep -x NudgeLamp >/dev/null; do sleep 0.2; done
  fi
}

if [[ "$mode" == "uninstall" ]]; then
  quit_running
  if [[ -x "$DEST/$APP_NAME/Contents/MacOS/NudgeLamp" ]]; then
    "$DEST/$APP_NAME/Contents/MacOS/NudgeLamp" --unregister-login-item || true
  fi
  # The presence sweeper's launchd job, the presence file, the ntfy settings and the keychain items.
  sweeper="io.github.yoshimoriryu.nudgelamp.presence-sweep"
  launchctl bootout "gui/$(id -u)/$sweeper" 2>/dev/null || true
  rm -f "$HOME/Library/LaunchAgents/$sweeper.plist"
  rm -rf "$HOME/Library/Application Support/NudgeLamp"
  for account in topic token; do
    security delete-generic-password -s io.github.yoshimoriryu.nudgelamp.ntfy -a "$account" >/dev/null 2>&1 || true
  done
  rm -rf "$DEST/$APP_NAME"
  say "Removed $DEST/$APP_NAME and its settings"
  exit 0
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

if [[ "$mode" == "release" ]]; then
  say "Downloading the latest release"
  # Only https, also for every redirect GitHub answers with, so nothing can downgrade the download.
  # A test URL set through NUDGE_LAMP_ZIP_URL may be file://.
  proto=(--proto '=https' --proto-redir '=https' --tlsv1.2)
  [[ -n "${NUDGE_LAMP_ZIP_URL:-}" ]] && proto=()
  if curl -fsL "${proto[@]+"${proto[@]}"}" "$ZIP_URL" -o "$work/NudgeLamp.zip"; then
    mkdir "$work/unzipped"
    ditto -x -k "$work/NudgeLamp.zip" "$work/unzipped"
    [[ -e "$work/unzipped/$APP_NAME" ]] && mv "$work/unzipped/$APP_NAME" "$work/$APP_NAME"
  else
    say "Download failed, building from source instead"
    mode=source
  fi
fi

if [[ "$mode" == "source" ]]; then
  command -v swift >/dev/null || die "Swift not found. Install the command line tools with: xcode-select --install"
  # Use this checkout when the script runs from one, otherwise clone the repo.
  src="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
  if ! grep -qs '"NudgeLamp"' "$src/Package.swift"; then
    say "Cloning $REPO"
    git clone --quiet --depth 1 "https://github.com/$REPO.git" "$work/src"
    src="$work/src"
  fi
  say "Building from source, this takes about a minute"
  "$src/scripts/build-app.sh" >/dev/null
  ditto "$src/build/$APP_NAME" "$work/$APP_NAME"
fi

[[ -d "$work/$APP_NAME" && ! -L "$work/$APP_NAME" ]] || die "no $APP_NAME was produced"

# Refuse a damaged or swapped bundle: it must be Nudge Lamp, its signature must cover every file,
# and its executable must be a regular file inside the bundle, not a link to somewhere else.
bundle_id="$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$work/$APP_NAME/Contents/Info.plist" 2>/dev/null || true)"
[[ "$bundle_id" == "io.github.yoshimoriryu.nudgelamp" ]] || die "$APP_NAME is not Nudge Lamp (bundle id '$bundle_id')"
exe="$work/$APP_NAME/Contents/MacOS/NudgeLamp"
[[ -f "$exe" && ! -L "$exe" ]] || die "$APP_NAME has no NudgeLamp executable"
codesign --verify --strict --deep "$work/$APP_NAME" 2>/dev/null || die "$APP_NAME failed its code signature check"

quit_running
mkdir -p "$DEST"
rm -rf "$DEST/$APP_NAME"
ditto "$work/$APP_NAME" "$DEST/$APP_NAME"

if [[ "$login" == "yes" ]]; then
  open "$DEST/$APP_NAME" --args --enable-login-item
else
  open "$DEST/$APP_NAME"
fi

say "Installed $DEST/$APP_NAME and started it."
say "Look for the critter in the menu bar. macOS will ask to allow notifications."
say "Click the critter for setup items if banners or terminal tab switching are not allowed yet."
