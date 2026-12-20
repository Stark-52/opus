# Opus

Native macOS quick-terminal multiplexer for **Claude Code** and **OpenAI Codex**, with support for custom commands.

Opus opens as a slide-down panel from the top of the active screen (or as a full main window, your choice), backed by a custom Unix-socket multiplexer that mirrors a shared session between the panel and a Terminal.app window. Multi-tab, nested splits, event-driven resize, optional custom appearance. No tmux, no dtach, no Hammerspoon — ~3MB bundle, 100% native Swift + SwiftTerm.

## Features

- **Four display modes** — pick how Opus shows up:
  - **Terminal.app + Quick Terminal** (default) — native Terminal window + slide-down panel, mirrored live.
  - **Quick Terminal + Main Window** — slide-down panel + a permanent NSWindow, mirrored live, no Terminal.app.
  - **Quick Terminal only** — just the slide-down panel.
  - **Main Window only** — just the standalone NSWindow.

  In every mode, all visible surfaces share the same Claude session (tab 0 of each subscribes to one `ClaudeBackend` broadcaster). Type in any surface — output appears everywhere.
- **Slide-down panel** (`Cmd+Ctrl+T`) — non-activating NSPanel, native blur, follows the active macOS Space, persists its size per display.
- **Main window** (`Cmd+Ctrl+M`) — standard NSWindow, fullscreen-capable, frame auto-saved across launches.
- **Multi-tab** — `Cmd+T` new private tab (own session), `Cmd+W` close current pane/tab, `Cmd+1..9` switch tab.
- **Codex tabs**. Press `Cmd+Shift+T` or right-click `+` and choose **New Codex Tab**. A little terminal robot sleeps at rest, types in cyan while working, raises a red arm for input and smiles in green when done. A split opens another Codex session. `Cmd+Ctrl+R` starts fresh and `Cmd+W` closes the pane. To reopen a conversation, use `Cmd+K` from Codex or **Resume Codex…** on the `+` menu. With a thread UUID or bridge id on the clipboard, choose **Resume Codex from Copied ID**.
- **Code mode tabs** — `Option+Cmd+T` (or Option-click, or a right click on the "+") opens a tab in Claude Code's code mode (`CLAUDE_CODE_EXPERIMENTAL_CODE_MODE=1` on that claude alone), marked `</>` before its title; a split keeps its tab's mode, and so does a restart. A code mode conversation can only go on in code mode, so resuming or continuing one reopens it that way: Opus remembers the conversations it started in code mode and recognises the others by their REPL tool calls. Such a tab has no Claude in Chrome and no computer use.
- **Bridge (`opus-attach ask`)**. Run `opus-attach ask "task"` from another session or script to open a background code mode tab and print the final answer. Omit the task to read stdin. Use `--normal` for plain Claude or `--gpt` for Codex. The foreground tab keeps the keyboard. Exit 0 means success, 1 means error, 2 means the tab needs a person, and 3 means the wait expired (default 540 seconds). Codes 2 and 3 return the session id on stdout. Read the answer later with `opus-attach reply <session> [--wait <s>]`. Use `opus-attach ask --to <session> "…"` to continue an unfocused idle tab or steer a running Codex turn. The tab stays open. Closing it ends the wait. The bridge uses the owner-only socket `/tmp/opus-bridge.sock` and never writes to tab 0.
- **Delegate to Codex**. `opus-attach ask --gpt "task"` runs a turn in a background Codex tab, keeps the keyboard in front and prints the final answer. See [the Codex bridge](#codex-bridge) for permissions and follow-ups.
- **Splits** — `Cmd+D` side-by-side, `Cmd+Shift+D` top/bottom. Nested via `NSSplitView` (iTerm2 conventions).
- **Per-conversation dangerous mode**: « Passer les permissions (bypass) » in the toolbar's ⋯ menu relaunches the shared Claude session with `--dangerously-skip-permissions` into the same conversation; Claude Code's own footer says when it is on.
- **Restart Session** (`Cmd+Ctrl+R`) starts a fresh session in the focused pane (private tabs restart in place; the shared pane restarts the shared session, and all its surfaces stay attached). Asks for confirmation by default ("Don't ask again" checkbox in the alert, re-enable in Settings → General).
- **Switch Project** — App/Dock menu of your 8 most recent working directories; picking one restarts the session in that project.
- **Settings** (`Cmd+,`) has four tabs.
  - **General** — initial command (Claude / shell / custom), skip-permissions default, resume-last-conversation (`--continue`), working directory, launch at login.
  - **Appearance** — default blur / transparent / custom tint color / background image, terminal font family + size (live).
  - **Display** — choose between the four display modes above.
  - **Codex** controls approvals and sandbox access for delegated tabs.
- **First-launch onboarding** — bundles macOS permission prompts upfront so they don't surprise you mid-session.
- **Session-ended overlay** — when Claude exits and there are no other live panes, you get a centered "Start new session" / "Close Opus" prompt instead of a frozen dead terminal.
- **Event-driven resize** — `opus-attach` reports SIGWINCH via a self-pipe; the broadcaster ioctls the master PTY and SIGWINCHes the child on focus change. No polling.
- **Cursor stays visible in Claude's TUI** — DECTCEM hide/show sequences (`\e[?25l` / `\e[?25h`) are filtered out before reaching SwiftTerm so the caret doesn't disappear inside the panel.
- **Find in scrollback** (`Cmd+F`) — a find bar over SwiftTerm's built-in search engine. Enter = previous match (searches up, toward older lines), Shift+Enter = next match (down, toward the bottom), Esc = close. `Cmd+G` / `Cmd+Shift+G` repeat the previous/next match without refocusing the bar.
- **"Claude needs you" notifications**: a terminal bell puts a hopping Claude on the Dock icon (a minute of hopping, then still), bounces the Dock once and posts a native notification when Opus is backgrounded, debounced so a bell storm collapses to one signal.
- **Pin** (⋯ menu of the panel's toolbar): disables panel autohide so it stays visible while you work in another app.
- **`opus-attach send`** — push a one-shot prompt into the live shared session from scripts, cron, git hooks, or Raycast, without attaching a terminal.
- **Font zoom** (`Cmd+=` / `Cmd+-` / `Cmd+0`) — live font size adjustment, plus a configurable scrollback ceiling in Settings.
- **Permission-mode picker**: the ⋯ menu's « Mode de permission » submenu picks a `--permission-mode` preset (default / plan / auto-accept edits), independent of bypass.
- **Claude avatar**. Each Claude tab shows a small animated Claude, cyan (working: its rays turn, it looks up now and then to think, a drop of sweat after five minutes) / red (needs input: it hops and waves a ray, faster after three minutes) / green (done: it smiles, after a burst of joy) / pale and asleep (resting), driven live by Claude Code's own hooks (`opus-hooks.json` injected into each Claude session, relayed over a Unix socket), with no polling and no scraping of the TUI. The eyes follow the pointer over the tabs, a click on an avatar makes it spin, the tab tooltip says for how long (`Claude t'attend depuis 4 min`), a new tab says hello with a spin, past 90 % of the week's usage the lids get heavy, and late at night it yawns. Hops squash and stretch, a finished turn throws confetti under a party hat, colors cross-fade between states, a sleeping avatar opens its eyes under the pointer, the calendar adds a nightcap (22 h to 7 h, asleep) or Santa's hat (from December 15th), it stretches and yawns when it gets up to work, nods when you answer, starts when Claude turns to ask, nods off after ten minutes of waiting, steams after thirty minutes of work, sneezes every fifteen, puffs its cheeks past 90 % of the context, wears sunglasses at the weekend and holds a coffee from 1 h to 5 h, falls asleep when the week's usage is spent and throws a party in the menu bar when a fresh week starts. A click on an avatar plays the next boop (spin, wink, jump). Five quick ones make it dizzy. VoiceOver reads each tab's title, state and how long. Reduce motion, or Opus > Animate Avatars for Opus alone, holds every avatar still.
- **Session avatars in the menu bar**. A waiting tab takes priority over a working tab, then a completed one, then an idle one. The character identifies the CLI. Click to visit a waiting or finished tab. Right-click for all tabs, their avatars and the animation toggle. The Dock follows pending attention when enabled. Cmd-drag removes the menu item. Bring it back with Opus > Show Avatars in Menu Bar.
- **Cmd+K conversation switcher** — fuzzy-search every Claude Code conversation on this machine (any project, any working directory), Enter resumes it into the shared session.
- **Toolbar and status bar**: tabs (compact, with their Claude avatar, `+` for a new one) and the Copier, Artifacts, Trousseau and ⋯ buttons sit in a toolbar of their own, monochrome and lit under the pointer; the status bar below names the memory the session carries and gives the context and the plan's usage as words and numbers (`contexte 36 % · semaine 23 % · 5h 2 %`), amber then red when they need attention, resets and token counts in the tooltip. Nothing floats over the terminal's text.
- **Where the figures come from**: the context percentage is parsed live from the transcript; Claude Code never says which context window a session runs with, so the ceiling is a Settings → Appearance preference (`opus.contextLimitTokens`, default 1,000,000), bumped automatically if usage ever exceeds it. The 5-hour and 7-day figures come from `~/Library/Application Support/Opus/usage.json`, which your Claude Code status line command keeps from its `rate_limits` input (newest reset per window, highest figure within one); sessions Opus spawns get `OPUS_PANE=1`, so that command can print nothing inside Opus. The memory comes from `~/Library/Application Support/Opus/memory/<session id>.json`, written by the memory-router mod.
- **Disposition** (Settings, Appearance): the toolbar on top with the status bar below, or everything in one bottom bar.
- **Click to place the cursor**: a plain click inside Claude Code's input (between its two `────` rules) sends the arrow keys that bring the cursor under it, one press per character, a wide character counting once. A click on another row of the input goes up or down first, then reads where the cursor landed. Ignored while scrolled back through history, and outside the input.
- **Cmd+click file:line** (a folder opens in the Finder, a PDF, image or video in its own app): click a file path (with optional `:line`) anywhere in the terminal to open a text file in your editor, even one with spaces in its name or wrapped onto the next row. A web address written without `https://` opens in the browser. Defaults to VS Code's own `code` CLI inside the app bundle when VS Code is installed (no need for its "Install 'code' command in PATH"), `code -g {target}` otherwise; there's no Settings UI for this yet, so change it with `defaults write com.stark52.opus opus.editorCommand "your-editor {target}"`.
- **Broadcast input** (`Cmd+Shift+I`) — type once, land in every pane of the active tab; armed panes get a lit border so you can't forget it's on.
- **Prompt jump** (`Cmd+Up` / `Cmd+Down`) — jump the scrollback straight to the previous/next submitted prompt.
- **Prompt history palette** (`Cmd+Shift+P`, v1.6) — fuzzy-search every prompt you've ever typed into Claude Code on this machine, any project or session, not just the active pane's scrollback. Enter inserts the picked prompt into the active pane without submitting it — you review and hit Return yourself, same feel as a paste.
- **Attachments** in Claude, code mode and Codex. Drop files onto a pane, copy them in Finder and press `Cmd+V`, or paste a screenshot taken with `Cmd+Ctrl+Shift+4`. Click a card to preview it or its × to remove it. **Insert** or the first **Return** puts the attachments in the prompt for review. Press **Return** again to submit.
- **Send to Claude** (`Cmd+Ctrl+S`) also works with the active Codex tab. In Finder it uses the selection directly and may request Automation access. With no selection or from another app it reads the clipboard. Configure the text around the references in Settings with `{clipboard}`.
- **Reading mode** (`Cmd+Shift+R` or the book button) shows the active pane's conversation with inline media, copy controls and a live activity line. Scroll up for earlier turns, eight at a time. Return sends a message and Shift+Return adds a line. With files on the shelf, the first Return inserts them and the next sends. It has the terminal's background and the whole width; the terminal keeps running underneath at its own size. Press Esc, `Cmd+Shift+R` or the Terminal button to return. Requests for input also restore the terminal. Each tab remembers its mode until closed. Enable **Start new tabs in reading mode** in General settings to make it the default.
- **Copy drawer** (`Cmd+Shift+C`, the Copier button, or a two-finger swipe to the right): the focused Claude or Codex pane's conversation, with a copy button per answer and per block. It opens at the latest answer. Scroll up to load earlier turns in pages of eight. Both the drawer and reading mode keep up to three pages while you browse. Scroll back down to reload newer pages. At the bottom, only the latest eight turns stay loaded and new replies come into view automatically. Local pictures, videos, PDFs and documents appear inline. A new reply with media opens the drawer once, when its pane is active and the dock is free. Disable this in Settings → General → Open replies with media automatically. Click a card for a larger preview, the play button to watch a video in place, or the file's copy button to paste it into Finder. In image previews, pinch, use the mouse wheel, or scroll with Cmd or Option to zoom at the pointer. Double-click to zoom in or fit, and drag or scroll with two fingers to pan. Remote links stay links. A copy keeps the formatting (headings, bold, lists, links, code, tables) where you paste it, in Notes, Mail, Google Docs, Notion or Slack, and stays plain text in a terminal or a field that takes only text; a code block copies as its code alone. It opens from the left.
- **Drawers on both edges, opened by swipe**: Copy on the left, Artifacts on the right; a two-finger swipe pulls one in and the drawer follows the fingers, settling open past a third of its width or on a fling, and the reverse swipe closes it. A drawer lies over the text and the terminal keeps its width, so Claude Code never redraws for it (on a new width it reprints its live region without clearing the scrollback, which repeated or dropped text at the seam).
- **Artifacts drawer** (`Cmd+Shift+A`, the Artifacts button, or a swipe to the left): what the session produced, newest first and grouped by moment (dernière heure, aujourd'hui, hier, then the day); images as large thumbnails, documents and folders with a magnifying glass on hover that shows them in the Finder; source and configuration files have their own Code tab and stay out of All. A shell command only adds the files it names, never its folders or URLs, and hidden files, caches, app bundles and Claude Code's own temporary files (outside the scratchpad) never show.

### What the CLI receives

Opus disables broadcast when staging attachments. Each image gets its own paste so a TUI with image support can attach it. Check the prompt before sending. Documents and folders are local paths the CLI can read with its existing permissions. The shelf shows PDF page counts and uses Spotlight page counts for other documents when available, falling back to file size. The Artifacts drawer lists output from all panes in the current tab.

For video, Opus uses AVFoundation to show the first available frame and duration, then supplies a quoted path, file size, duration, dimensions, frame rate and audio presence where available. It includes a folder of up to six timestamped JPEG samples. Try asking “Inspect the sampled frames in order and describe what changes.” A short event may fall between samples. The original path lets the CLI inspect a closer interval. **Path only** means a preview or conversion was unavailable. Opus makes no model requests and requires no external video tools.

Screenshots, compatible copies of photos and video samples live in private subfolders of `$TMPDIR/Opus-Attachments`. Removing a pending item discards its temporary files. Inserted copies remain available to the CLI and become eligible for cleanup after 24 hours on the next launch that prepares temporary files. Save anything you want to keep separately.

## Build

```bash
./build.sh
```

Produces `Opus.app` next to the script and installs `opus-attach` to `~/.local/bin/`. Move `Opus.app` to `~/Applications/` and run.

```bash
cp -R Opus.app ~/Applications/
codesign --force --sign - --deep ~/Applications/Opus.app
open ~/Applications/Opus.app
```

Pin to the Dock once it's running.

To watch the avatar without restarting an Opus in use, run `swift build` then `.build/debug/Opus --avatar-preview`: one window with the avatar's real views on made-up states, and nothing a running Opus shares (no sockets, no dtach, no hotkeys). `--avatar-preview --snapshot <dir>` writes its frames as PNGs for eight seconds, which works with the screen locked.

## Wire-up in your shell

Optional: add a `claude-join()` function to your `~/.zshrc` so you can voluntarily attach a Terminal.app tab to the panel's shared session whenever you want, instead of starting a fresh `claude`:

```zsh
claude-join() {
    if [ -S /tmp/opus.sock ]; then
        exec opus-attach
    else
        command claude "$@"
    fi
}
```

Run `claude-join` when you want this tab mirroring the shared session; run plain `claude` for an independent one. It's a voluntary attach, not an override of `claude` itself.

### Push a prompt from anywhere

    opus-attach send "run the test suite and fix failures"   # submits
    opus-attach send -n "half-typed thought"                  # types without submitting

Works from scripts, cron, git hooks, Raycast: anything that can run a binary
can drive the live Claude session.

The socket now runs in every display mode (not just when Terminal.app is
part of the mix), so `claude-join`/`opus-attach` mirroring and `send` both
work regardless of which display mode Opus is set to.

Quote your text, especially with apostrophes: `opus-attach send "don't forget"`.

### Codex bridge

Use the native `codex` CLI on the login shell's PATH. Sign in and review workspace trust in Codex before delegating. A manual tab starts in the directory selected in Settings → General. The shared session and Terminal.app mirror keep their usual command. Manual Codex tabs use Codex's own configuration. Claude's hooks, usage and context figures and permission menu stay with Claude tabs. Both drawers work in Codex tabs, including resumed conversations.

A new `ask --gpt` tab starts in the caller's current directory. Use `--cd <dir>` to choose another existing directory. Relative paths resolve from the caller. This directory sets the Codex workspace and the scope of workspace edits.

```sh
opus-attach ask --gpt --cd . "Review the changes."
opus-attach ask --gpt --cd . --write "Fix the failing unit test."
```

`--write` selects `workspace-write` for that launch only. A follow-up through `--to` uses the same process, directory and permissions. Both flags require a new Codex tab. Restarting keeps the workspace and reapplies the defaults from Settings.

From a Claude session or a shell, run these commands individually. The second command intentionally returns status 3, so avoid `set -e` for that line.

```sh
opus-attach ask --gpt "Reply with only READY."
id=$(opus-attach ask --gpt --wait 0 "Remember 37. Reply with only OK.")
opus-attach reply "$id" --wait 120
opus-attach ask --to "$id" "What number did I give you? Reply with digits only."
```

The expected answers are `READY`, `OK` and `37`. Omit the task to read stdin. The bridge sends progress and the Opus id (`codex-…`) to stderr. Exit 0 prints the answer, 1 indicates an error, 2 asks you to check the tab, and 3 means the wait expired (default 540 seconds). Codes 2 and 3 print the id on stdout. Poll with `opus-attach reply "$id" --wait 0`. Keep the delegated tab unfocused. On an idle Codex tab, `--to` starts a follow-up. During work it steers the current turn. Both callers receive that turn's final answer. Opus refuses to type into a recorded approval or question prompt. A restart ends that handle and starts fresh without replaying the task. The latest 100 rollout locations are remembered for reading replies and resuming by copied id after close.

To try steering, run these lines in a shell without `set -e`. Wait until Codex is running the command before submitting the correction. Both reads should print `BLUE`.

```sh
id=$(opus-attach ask --gpt --wait 0 "Run sleep 12, wait for it to finish, then reply with exactly DONE.")
sleep 6
opus-attach ask --to "$id" "Reply with exactly BLUE instead."
opus-attach reply "$id"
```

Settings → Codex defaults to `--ask-for-approval never --sandbox read-only`. This lets unattended tasks inspect files without pausing for permission or editing the workspace. Choose `workspace-write` in Settings only if you want edits enabled by default. Choose `on-request` or `untrusted` if you can answer prompts in the tab. Changes apply to new delegated processes. Codex may show a prompt without recording it in the rollout, in which case the caller can time out with code 3. Check the tab and use `reply` after answering. Opus leaves Codex's `notify` program untouched.

### Live Codex bridge test

With a signed-in Codex CLI, run the opt-in test below. `OPUS_CODEX_E2E_DIR` names a folder Codex already trusts: in an untrusted one the TUI stops on its trust prompt before any turn. It uses three real model turns in a private SwiftTerm PTY with read-only access. It checks startup, rollout discovery, the initial answer, a follow-up and steering during a long turn. The test needs no running Opus app or bridge socket.

```sh
OPUS_CODEX_E2E=1 OPUS_CODEX_E2E_DIR="$PWD" swift test --disable-sandbox --filter CodexIntegrationTests.testLiveCodexBridge
```

## Architecture

```
Opus.app
├── ClaudeBackend (singleton, owns child PTY via SwiftTerm LocalProcess)
│     └── multi-subscriber broadcast — same bytes to every client
├── OpusPreferences (UserDefaults singleton)
├── ClaudeSessionLocator (session-ID lookup for --resume)
├── QuickTerminalPanel (NSPanel) → embeds TerminalContainerView
├── MainTerminalWindow (NSWindow) → embeds TerminalContainerView
├── TerminalContainerView (shared NSView — tabs + panes + splits + tab bar)
│     ├── tab 0 → ClaudeBackend subscriber (shared with every other live surface)
│     ├── private panes → PrivateTerminalTab, own PTY
│     └── splits via NSSplitView (nested, axis-mixed)
├── SettingsWindowController (General / Appearance / Display / Codex tabs)
├── BridgeServer → Claude hooks or CodexBridge + CodexRollout
├── OnboardingWindowController (first-launch TCC prompts)
├── SocketServer (/tmp/opus.sock, always running regardless of displayMode)
│     └── opus-attach clients — Terminal.app windows
└── EventSocketServer (/tmp/opus-events.sock) — Claude Code hook bus
      ├── HookSettingsWriter injects opus-hooks.json into every spawned claude
      ├── ClaudeStateStore — live per-session activity, feeds the tab and menu bar avatars + notifications
      └── SessionIndex / ContextMeter — Cmd+K switcher + context usage bar read transcripts directly
```

The 9-byte control protocol prefix: `ESC O p u s + cols(2 BE) + rows(2 BE)`. Sent client → server on initial connect and every SIGWINCH.

For deeper internals (PTY ownership model, NSPanel macOS 14+ quirks, NSSplitView pitfalls, AZERTY keyboard handling), see [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

## Requirements

- macOS 13+
- Swift 5.9+ (Xcode 15+)
- `claude` CLI in `$PATH` (only if you keep the default Claude preset; pick "Interactive shell" or a custom command in Settings if you want Opus as a general drop-down terminal)
- Native `codex` CLI on PATH for Codex tabs (rollout format based on 0.178.0)
- A Nerd Font (`MesloLGS NF` recommended) for proper rendering, falls back to SF Mono / Menlo

## Status

Personal project shipped by [@Stark-52](https://github.com/Stark-52). Battle-tested on macOS Tahoe (26.x) with French AZERTY layout. Pull requests welcome but not actively solicited. Bug reports via GitHub Issues are read.

## Changelog

- 2026-11-10: an animated Claude avatar replaces the activity dot, in the tabs, the menu bar, the Dock tile, the Cmd+K rows, the ended-session overlay and the empty Artifacts drawer.
- 2026-10-30: SwiftTerm 2.0 line (1.99.x): a row Claude Code rewrites no longer keeps the soft wrap of the text it replaced, which used to scatter the scrollback on a diagonal after a resize. Drawers lie over the terminal instead of resizing it. Integrated chrome: a toolbar and a status bar in place of the floating buttons, the gauge and the bottom tab bar (or one bottom bar, in Settings); the memory the session carries in the status bar; Copy drawer on the left, Artifacts on the right, both opened by a two-finger swipe; Artifacts grouped by moment with a Code tab. Clicks on the bottom rows land on their row, and move the cursor on the press. The tab bar is no longer cut along its bottom edge.
- v1.6 (2026-08-12): prompt history palette, global send-to-Claude hotkey, task drawer, bracketed paste for multi-line input.
- v1.5 (2026-08-12): visual harmonization — bottom status rail, one color per meaning, shared theme tokens.
- v1.4.2 (2026-08-12): clickable Cmd+K rows, arrow-key search navigation with a match counter, a visible context readout.
- v1.4.1 (2026-08-11): live-smoke fixes — visible status dot in single-tab mode, context bar placement, pin button z-order, legible Cmd+K palette, Cmd+F searches up through the full scrollback.
- v1.4 (2026-08-11): the Claude cockpit — hook-driven state bus, activity dots, Cmd+K switcher, context meter, Cmd+click paths, broadcast input, prompt jump, deterministic session ids.
- v1.3 (2026-08-11): Cmd+F search, attention notifications, panel pin, opus-attach send, font zoom + scrollback setting, permission-mode picker, transcript-marker env fix.
- v1.2.2 (2026-08-10): 12 bugfixes from the multi-agent review — restart targets the focused pane, SIGPIPE hardening, Caps Lock shortcuts, panel toggle race, and more.

## License

MIT — see [LICENSE](LICENSE).
