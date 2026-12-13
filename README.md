# Nudge Lamp

![Nudge Lamp in each mood](docs/showcase.gif)

A macOS menu bar light bulb that tells you when a Claude Code session needs you: a permission prompt, a question, or a finished turn. Run several Claude Code sessions at once, look away, and the bulb, a sound, a banner or a push to your phone tells you which one is waiting. Click it to jump straight to that session's terminal tab in iTerm2, Terminal, Ghostty or Rex.

Free and open source. Uses about 0.5% CPU and 13 MB of memory, and uses no tokens. Website: [yoshimoriryu.github.io/nudge-lamp](https://yoshimoriryu.github.io/nudge-lamp/)

## What it shows

| Mood | Meaning |
| --- | --- |
| ![blocked](docs/blocked.gif) | A session is waiting on a permission prompt or a question. |
| ![finished](docs/finished.gif) | A session finished its turn and you have not looked yet. |
| ![working](docs/working.gif) | A session is working. |
| ![idle](docs/idle.gif) | Nothing is running. |

The number next to the bulb counts the sessions that need you. When a session starts waiting, you also get a sound and a banner. Click a session in the menu or the banner to jump to it.

## It goes for walks

![The bulb hops out of its socket and strolls along the menu bar](docs/walk.gif)

When nothing has changed for a while, the bulb unplugs itself and strolls along your menu bar. It hurries past the notch and stops now and then.

![Looks around, waves, stretches and naps](docs/tricks.gif)

Click it, or let a session need you, and it panics and dashes home. Once it plugs back in, it shines again.

![A click sends the bulb running home, where it lights up](docs/click.gif)

Turn on **Settings → Walk When Idle** in the menu to let it out. It is off by default.

## Terminals

| Terminal | Click a session | Knows which tab you are on |
| --- | --- | --- |
| iTerm2, Terminal, Ghostty | Opens the exact tab | Yes, so it stays quiet while you watch |
| Rex, and any terminal you add a rule for | Opens the exact pane (for Rex sessions other than the one on screen, turn on Remote Control in Rex Settings > General) | Rex: yes, by the focused pane of each Rex session's front tab, so a session that is not on screen can count as seen. Other rules: if they have `focus` |
| Any other (VS Code, Warp, kitty, WezTerm and more) | Brings the app to the front | No |

To teach Nudge Lamp another terminal, add a rule to `~/.config/nudge-lamp/terminals.json`. A rule applies when the session's environment has `env` set, and runs `reveal` with that environment, with no shell. `{env:NAME}` becomes the session's variable and `{tty}` its terminal device. A bare program name is looked up in `/opt/homebrew/bin`, `/usr/local/bin`, `/usr/bin` and `/bin`, not the session's PATH; use a full path for anything else. `app`, optional, is the bundle ID to bring to the front first. `focus`, optional and used only with `app`, is a command filled in the same way that exits 0 when the session's pane is the one in front; Nudge Lamp runs it while `app` is the front app, so a session you are watching stays quiet. Your rules are tried before the built-in Rex rule, and `--doctor` shows whether the file loaded.

```json
[
  { "name": "WezTerm", "env": "WEZTERM_PANE", "reveal": ["wezterm", "cli", "activate-pane", "--pane-id", "{env:WEZTERM_PANE}"] },
  { "name": "tmux", "env": "TMUX_PANE", "reveal": ["tmux", "select-window", "-t", "{env:TMUX_PANE}", ";", "select-pane", "-t", "{env:TMUX_PANE}"] }
]
```

## Install

```sh
curl -fsSL https://raw.githubusercontent.com/yoshimoriryu/nudge-lamp/main/install.sh | bash
```

Or with Homebrew:

```sh
brew tap yoshimoriryu/tap
brew trust yoshimoriryu/tap
brew install --cask nudge-lamp
```

Homebrew puts it in `/Applications` and does not start it. Open it once, then use System Settings > Privacy & Security > Open Anyway, since it is signed ad hoc and not notarized.

Needs macOS 15 or later, on Apple silicon or Intel. Run the same command to update. Add `-s -- --uninstall` after `bash` to remove it, or `-s -- --no-login` to skip starting it at login.

On first launch macOS asks to allow notifications and to let Nudge Lamp control your terminal. If you said no, click the bulb and use the Setup items at the top of the menu.

If you download the zip from the releases page with a browser, macOS blocks the first launch. Open System Settings > Privacy & Security and click Open Anyway.

## Settings

**Settings** in the menu has a size picker with four sizes, a sound picker for each event, a banner switch, a switch for the animated bulb, Walk When Idle and an Open at Login switch. Hover over a sound in the picker to hear it. Send Test Nudge plays the waiting sound and shows a sample banner.

**Pomodoro** in the menu starts a 25 minute focus timer or a 5 minute break. The minutes left show next to the bulb. When time is up you get a sound (pick it under **Sound When Done**) and a banner, and you start the next one yourself.

## On your phone

Nudge Lamp can reach your iPhone in two ways. Both live under **Settings → Phone** in the menu.

### Mute the Claude app's pushes while you are at the Mac

Claude Code's [Remote Control](https://code.claude.com/docs/en/remote-control) can push to the Claude iPhone app when a session needs you. Turn on **Push when actions required** in `/config` to get them. By default it only holds back while the terminal is focused, so you can get a push for a prompt you are already looking at.

Nudge Lamp keeps a marker file that exists only while you are at the Mac: the screen is unlocked and awake and you used the keyboard or mouse within the last two minutes (see **Away After No Input For**). Claude Code skips its pushes while that file exists.

To switch it on, choose **Settings → Phone → Set Up Claude Code…**. Nudge Lamp also offers this once, a few seconds after its first launch. Nothing changes until you click **Add**. Then Nudge Lamp:

- adds one `CLAUDE_CLIENT_PRESENCE_FILE` line under `"env"` in `~/.claude/settings.json`,
- turns on **Push when actions required**, the same switch as in `/config` (`inputNeededNotifEnabled`). You can untick this in the dialog,
- leaves every other byte of the file as it was, checks the result before saving, and keeps the original next to it as `settings.json.nudgelamp-backup`,
- follows a link into a dotfiles repo and edits the real file, keeping its permissions,
- changes nothing if the file is not valid JSON, or if Claude Code saves it at the same moment.

**Remove Claude Code Settings…** in the same menu takes out exactly those lines. Start new sessions afterwards, since running ones keep their old settings, and start them with Remote Control, for example `alias cc='claude --remote-control'`.

To do it by hand instead, add this under `"env"`, with your own home folder in the path:

```json
"env": {
  "CLAUDE_CLIENT_PRESENCE_FILE": "/Users/you/Library/Application Support/NudgeLamp/present"
}
```

Nudge Lamp removes the file:

- when you lock the screen, when the Mac sleeps, and when no real keyboard or mouse input arrives after a wake,
- when it quits, is stopped (`pkill`, logout), crashes or is force quit,
- when its main thread stops responding for 10 seconds.

A force quit sends SIGKILL, which no app can catch, so two helpers watch from outside. Both wait in the kernel and use no CPU:

- **Guard:** a small second copy of the app (`NudgeLamp --presence-guard`, about 8 MB). It removes the file the moment the app exits, however it exits. If the guard is killed, the app starts a new one.
- **Sweeper:** a launchd job (`~/Library/LaunchAgents/io.github.yoshimoriryu.nudgelamp.presence-sweep.plist`) that runs only while the file exists. The file holds the app's process ID. If that process is gone, the sweeper removes the file. launchd restarts the sweeper within 5 seconds if it is killed. That covers killing every Nudge Lamp process at once, and a restart after a crash. macOS may show a "Background Items Added" notice the first time.

`install.sh --uninstall` removes the launchd job, the file, the ntfy settings and the keychain items.

Only real keyboard, mouse and trackpad input counts. Mouse jigglers and remote-control tools do not make you look present.

Claude Code checks the file once, at the moment it would push. A prompt that appears after you walk away, but before **Away After No Input For** runs out, still finds the file. The Claude app stays quiet and never tries again. No file can fix that afterwards, because Claude Code has already decided. Two ways to deal with it:

- Shorten the window. **Away After No Input For** goes down to 15 seconds. The cost is a push now and then while you sit reading without touching anything.
- Close it. ntfy pushes below cover exactly these waits. Set **Push For** to **Only Waits the Claude App Skipped** and ntfy sends exactly those waits, so nothing is pushed twice.

### Push through ntfy when you are away

For sessions you did not start with Remote Control, Nudge Lamp can push through [ntfy](https://ntfy.sh), a free push app for iPhone and Android.

1. Choose **Set Up ntfy…**. Nudge Lamp makes a random 130-bit topic, keeps it in your login keychain, and shows it.
2. Install ntfy on your iPhone, tap **+** and paste the topic.
3. Turn on **Push When I'm Away**, then try **Send Test Push**.

A push goes out when a session has waited for 30 seconds (**Push After**) and you are away from the Mac. Each wait is pushed once. Sessions that start waiting together share one push. A run of prompts in one session sends at most one push every two minutes, and the rate limit allows 5 pushes in a burst, then one every two minutes. If a push fails, for example while Wi-Fi reconnects after wake, it is retried after 30 seconds, then 1, 2, 4 and 8 minutes, and then every 10 minutes.

What a push contains: only how many sessions need you. **Include Session Names** adds their names and what they wait for. Folders, prompts and code are never sent.

Security notes:

- On ntfy.sh anyone who knows the topic can read your pushes. The topic works like a password, so keep it private. Nudge Lamp sends it in the request body, never in the URL, and never logs it.
- The topic and any access token live in your login keychain, so other programs cannot read them without macOS asking you. Nudge Lamp is signed ad hoc, so after each update macOS asks once whether the new copy may read them. Choose Always Allow.
- `~/Library/Application Support/NudgeLamp/ntfy.json` holds only the server address. The folder is owner-only (`700`) and the file must be owner-only (`600`). Nudge Lamp refuses to read the file if others can, the same way ssh treats a private key.
- To use your own server, edit `server` in that file. To add an access token, add `"token": "tk_..."`. Nudge Lamp moves it into the keychain and removes it from the file. Servers must use https. Plain http is allowed only for `localhost`. Redirects are never followed, so a token cannot leak to another host.

**Push For** decides which waits go through ntfy:

- **Every Wait** (default): every session that waits while you are away. Use it for sessions without Remote Control. Remote Control sessions may then push through both the Claude app and ntfy.
- **Only Waits the Claude App Skipped**: only waits that began while the presence file was muting the Claude app. Use it when all your sessions run with Remote Control, to fill the gap above without duplicates.

## Notes

- Uses about 0.5% CPU and 13 MB of memory. `make resources` checks this before every release.
- Reads session state with `claude agents --json`, which runs on your Mac and uses no tokens.
- Nothing leaves your Mac unless you set up ntfy pushes.

## FAQ

### How do I get notified when Claude Code needs permission?

Install Nudge Lamp. When a session stops at a permission prompt or asks a question, the bulb turns red, shows how many sessions are waiting, plays a sound and shows a banner. Click the banner or the session in the menu to go to it.

### How do I know when Claude Code is done?

When a session finishes its turn, the bulb turns amber and stays that way until you look at that session. If you are already watching that tab in iTerm2, Terminal or Ghostty, it stays quiet.

### Can I get a push on my phone when Claude Code is waiting?

Yes. Under **Settings → Phone** in the menu, Nudge Lamp can push through [ntfy](https://ntfy.sh) when you are away from the Mac. It can also mute the Claude app's own pushes while you are at the Mac. See [On your phone](#on-your-phone).

### I run many Claude Code sessions in parallel. Which one needs me?

The menu lists every session with its state. The count next to the bulb shows how many need you, and clicking a session opens its exact terminal tab or pane.

### Does it work with my terminal?

iTerm2, Terminal, Ghostty and Rex jump to the exact tab or pane. For any other terminal you can add a one-line rule; see [Terminals](#terminals). Without a rule it brings the app to the front.

### Does it read my code or send anything anywhere?

No. It only reads session status from `claude agents --json` on your Mac. Nothing leaves the Mac unless you turn on ntfy pushes, and those contain only a count of waiting sessions unless you choose to add their names.

## Development

```sh
make test      # unit tests
make run       # build and open from build/
make doctor    # print setup and permission status
make resources # check CPU and memory against the budget
make release   # publish a universal build to GitHub releases
```

GitHub Actions runs the unit tests, the app build and the CPU and memory check on every push to any branch, and on pull requests from forks.

## License

MIT. Nudge Lamp is an independent project. It is not affiliated with or endorsed by Anthropic.
