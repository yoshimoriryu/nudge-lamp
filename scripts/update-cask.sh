#!/usr/bin/env bash
# Writes the Homebrew cask for VERSION and the SHA-256 of ZIP into yoshimoriryu/homebrew-tap,
# so `brew upgrade` sees each release. `make release` runs it after publishing.
#
#   scripts/update-cask.sh VERSION ZIP           print the cask
#   scripts/update-cask.sh VERSION ZIP --publish commit it to the tap repo through the GitHub API
set -euo pipefail

version="$1"
sha="$(shasum -a 256 "$2" | cut -d' ' -f1)"
tap="yoshimoriryu/homebrew-tap"
path="Casks/nudge-lamp.rb"

cask="$(cat <<EOF
cask "nudge-lamp" do
  version "$version"
  sha256 "$sha"

  url "https://github.com/yoshimoriryu/nudge-lamp/releases/download/v#{version}/NudgeLamp.zip"
  name "Nudge Lamp"
  desc "Menu bar light that shows when a Claude Code session needs you"
  homepage "https://yoshimoriryu.github.io/nudge-lamp/"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on macos: :sequoia

  app "Nudge Lamp.app"

  uninstall launchctl: "io.github.yoshimoriryu.nudgelamp.presence-sweep",
            quit:      "io.github.yoshimoriryu.nudgelamp"

  zap trash: [
    "~/Library/Application Support/NudgeLamp",
    "~/Library/LaunchAgents/io.github.yoshimoriryu.nudgelamp.presence-sweep.plist",
    "~/Library/Preferences/io.github.yoshimoriryu.nudgelamp.plist",
  ]

  caveats <<~EOS
    Nudge Lamp is signed ad hoc, not notarized, so macOS blocks the first launch.
    Open it once, then choose System Settings > Privacy & Security > Open Anyway.
    Turn on Open at Login in its menu to start it with your Mac.

    If you installed it with install.sh before, quit it and delete
    ~/Applications/Nudge Lamp.app so only one copy runs.
  EOS
end
EOF
)"

if [[ "${3:-}" != "--publish" ]]; then
  printf '%s\n' "$cask"
  exit 0
fi

current="$(gh api "repos/$tap/contents/$path" --jq .sha 2>/dev/null || true)"
gh api -X PUT "repos/$tap/contents/$path" \
  -f message="nudge-lamp $version" \
  -f content="$(printf '%s\n' "$cask" | base64)" \
  ${current:+-f sha="$current"} >/dev/null
echo "Updated $tap: nudge-lamp $version"
