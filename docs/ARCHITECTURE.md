# Architecture

How Opus is wired internally. Aimed at contributors and curious readers.

## Components

```
Opus.app
├── AppDelegate
│     ├── installAppMenu()           — minimal menu bar (Settings…, Quit)
│     ├── registerHotkey()           — Carbon RegisterEventHotKey for Cmd+Ctrl+T / Cmd+Ctrl+M / Cmd+Ctrl+R / Cmd+Ctrl+S (v1.6)
│     ├── SocketServer               — Unix domain socket at /tmp/opus.sock, always running regardless of displayMode; also serves `opus-attach send` one-shot prompt injection
│     ├── EventSocketServer          — Unix domain socket at /tmp/opus-events.sock, the read side of the Claude Code hook bus (Task 1); feeds ClaudeStateStore
│     ├── QuickTerminalPanel?        — slide-down NSPanel host (panel/both modes)
│     ├── MainTerminalWindow?        — standalone NSWindow host (main/both modes)
│     ├── SettingsWindowController   → NSTabView with General / Appearance / Display / Codex
│     ├── OnboardingWindowController — first-launch TCC prompts
│     └── launchTerminalSession()    — AppleScript spawns Terminal.app + opus-attach (only when displayMode includes the native surface)
│
├── ClaudeBackend (singleton)
│     ├── owns a single LocalProcess (SwiftTerm) running the configured command
│     ├── broadcasts incoming bytes to all subscribers (panel pane, socket clients)
│     ├── currentSessionId — the id Opus itself minted (--session-id) or was told (--resume); primary source of "what session is this", nil only after a --continue launch (Task 6)
│     ├── setPrimarySize(cols, rows) → ioctl(TIOCSWINSZ) on master FD via Mirror reflection on .childfd
│     ├── send(data:) — forwards stdin bytes from any client into the PTY
│     └── restart(resume:) — SIGTERM child (SIGKILL after 1.5 s), respawn with optional --resume / --dangerously-skip-permissions
│
├── ClaudeSessionLocator — --resume ID fallback for the one case ClaudeBackend.currentSessionId can't cover: a --continue-launched session
│     └── encodes cwd → project-dir name, takes most-recently-modified UUID *.jsonl in ~/.claude/projects/<encoded>/
│
├── HookSettingsWriter — generates opus-hooks.json (--settings), injected into every spawned claude; lives at ~/Library/Application Support/Opus/opus-hooks.json
│     └── six pure-observer hooks (UserPromptSubmit/PreToolUse/PostToolUse/Notification/Stop/SessionStart), each firing `opus-attach event <Name>` → EventSocketServer
│
├── ClaudeStateStore (singleton) — live per-session PaneActivity, built from the hook bus
│     ├── idle/working/needsInput/done, drives the tab-bar dot color and ClaudeAttention's precision
│     └── owns pane↔session binding (paneSessionIds/pendingSpawns) — see its own doc comments for the direct-bind vs spawn-order-FIFO split
│
├── SessionIndex / SessionSwitcherPanel — Cmd+K conversation switcher
│     ├── SessionIndex scans ~/.claude/projects/*/*.jsonl (bounded 16KB head read per file, plus a 40KB tail read to catch a fresher ai-title record) across every project on this machine
│     └── SessionSwitcherPanel fuzzy-filters by title/cwd, resumes the pick into the shared session (tab 0)
│
├── PromptHistory / PromptPalettePanel (v1.6) — Cmd+Shift+P prompt-history palette
│     ├── PromptHistory tail-reads ~/.claude/history.jsonl (512KB budget from EOF, append-only/newest-last), parses `display`/`pastedContents`, dedupes by exact prompt text keeping the most recent occurrence, returns newest-first
│     └── PromptPalettePanel — structural copy of SessionSwitcherPanel's panel mechanics (620×420, forced .darkAqua); fuzzy-filters by text/project with current-project prompts surfaced first; Return/double-click INSERTS the full picked text into the active pane via `TerminalContainerView.insertIntoActivePane` WITHOUT submitting it — same "review, then Return yourself" feel as a paste
│
├── TaskListReader / TodoDrawerView (v1.6) — Cmd+Shift+T task drawer, the active pane's bound Claude session's task list
│     ├── TaskListReader loads `~/.claude/tasks/<session-id>/<n>.json` (numeric-filename order; `.lock`/`.highwatermark` and non-numeric names ignored), a missing/unrecognized `status` falls back to `.pending`, a missing session directory returns `[]` rather than erroring
│     └── TodoDrawerView — dumb display component owning no I/O or timer; TerminalContainerView resolves the active pane's bound session, reads+parses off a background queue (`DispatchQueue.global(qos: .utility)`), and hands the resulting `[ClaudeTask]` to `tasks`. No bound session → empty array → the drawer's own empty state, never a guess at some other session's tasks.
│
├── ContextMeter — context-window usage parsing (pure), fed into the status rail below
│     └── parses the ACTIVE tab's session's live transcript tail for `message.usage` token counts, refreshed on a timer
│
├── OpusTheme (v1.5) — single source of truth for colors + layout metrics (cream/cyan/amber/red/green, corner radii, insets)
│     └── every view reads from here; contextColor(fraction:)/activityColor(_:) give each color exactly one meaning across the app
│
├── StatusRailView (v1.5) — bottom status rail replacing the old top-right "ctx NN%" label + PaneActivityDot + the 4pt ContextMeterBar strip
│     └── context-usage gauge + the active tab's activity dot + a "NN% · NNk" readout, wired by TerminalContainerView.applyContextMeterResult
│
├── PathDetector — pure token-scan for Cmd+click file[:line] detection in terminal text, across wrapped rows and spaces in names
│     └── TerminalContainerView resolves the result against cwd and opens a text file (TextSniffer) via `OpusPreferences.editorCommand`, any other file in its own app
│
├── TerminalContainerView (NSView)
│     ├── tabs[] / tabPanes[][] / tabActivePaneIndex[] / tabTitles[]
│     ├── OpusTabBar at the bottom (hidden when single tab), dots sourced from ClaudeStateStore
│     ├── StatusRailView (v1.5) at the very bottom, below OpusTabBar — context gauge + active tab's activity dot + readout
│     ├── TodoDrawerView (v1.6) — right-side drawer, Cmd+Shift+T; its bottom constraint tracks terminalAreaBottomConstraint's own constant (never a fixed value) so it stays clear of the status rail/tab bar band regardless of tab count
│     ├── OpusSplitView for nested Cmd+D / Cmd+Shift+D splits
│     ├── TabPane abstraction
│     │     ├── shared  → ClaudeBackend subscriber, no own process (mirrors Terminal.app)
│     │     └── private → own PrivateTerminalTab wrapping LocalProcess
│     ├── TerminalViewDelegate impl (send/sizeChanged/setTerminalTitle/clipboardCopy/…)
│     ├── FindBarView — Cmd+F find bar over SwiftTerm's built-in scrollback search (Enter = previous match/up, Shift+Enter = next match/down, Esc = close); Cmd+G/Cmd+Shift+G repeat the same two directions, also backs Cmd+Up/Down prompt jump (searches "❯ ")
│     ├── broadcastArmed — Cmd+Shift+I fans keystrokes out to every pane of the active tab, lit border while armed
│     ├── deliverAsPaste(_:) wraps ordinary text per target using that pane's negotiated bracketed paste mode. Ctrl-C travels as raw bytes.
│     ├── AttachmentShelf shows the active pane's draft just above the bottom bar.
│     └── copySelectionToPasteboard() / pasteFromPasteboard()
│
├── ClaudeAttention (singleton)
│     └── turns terminal BELs into a Dock badge + notification ("Claude needs you") when Opus is backgrounded, debounced 3s
│
└── OpusPreferences (singleton)
      ├── UserDefaults-backed key/value store
      ├── posts opusPreferencesDidChange on every write
      ├── permissionMode → shield's right-click `--permission-mode` preset (default/plan/acceptEdits)
      ├── editorCommand → Cmd+click target for PathDetector hits (default `code -g {target}`)
      └── resolvedSpawnCommand() → assembles the `/bin/zsh -c` payload, including `--session-id <id>` (fresh spawns) and `--settings <opus-hooks.json path>` (every `.claude`-preset spawn)

Tests/OpusTests/          — 251 unit tests
      ├── spawn-command flag assembly
      ├── ClaudeSessionLocator (cwd encoding, UUID selection, --continue fallback)
      ├── MRU recent-projects list
      ├── cockpit: ClaudeStateStore transitions/binding, SessionIndex parsing, ContextMeter parsing, PathDetector token-scan, HookSettingsWriter, EventSocketServer parsing, prompt-marker-selection predicate
      └── v1.6: PromptHistory parsing/tail-window/dedup, TaskListReader parsing/sorting/ignore-rules, bracketed-paste wrapping (BracketedPasteTests), send-to-Claude template composition (SendToClaudeTests)
```

## Hosting model

Two hosts can embed a `TerminalContainerView`:

- **QuickTerminalPanel** — borderless NSPanel slide-down. Wraps the container in a `NSVisualEffectView` + tint `NSView` + optional `NSImageView` (appearance). Owns the show/hide animation, the hotkey monitor, the appearance applier, and the ↗ button.
- **MainTerminalWindow** — standard NSWindow, frame auto-saved across launches via `setFrameAutosaveName`, fullscreen-capable. No appearance wrapping (uses default macOS chrome).

Each host implements `TerminalContainerHost` (provides `hostWindow: NSWindow?` and `openInTerminalRequested()`).

Both hosts create their container with `useSharedTab0: true`, so each surface's tab 0 subscribes to the same `ClaudeBackend` broadcast. With `displayMode == .panelAndMain`, the panel and the main window mirror each other live (and the panel mirrors Terminal.app via `opus-attach` in `nativeAndPanel`). `Cmd+T` always spawns a private tab — those keep their own `LocalProcess` and don't sync between surfaces.

## Display modes

`OpusPreferences.displayMode` picks which surfaces are alive at launch:

| Mode | Panel | Main Window | Terminal.app + socket |
|---|---|---|---|
| `nativeAndPanel` (default) | ✓ | — | ✓ |
| `panelAndMain` | ✓ | ✓ | — |
| `panelOnly` | ✓ | — | — |
| `mainOnly` | — | ✓ | — |

`AppDelegate.applicationDidFinishLaunching` reads the mode once and gates: socket server startup, `launchTerminalSession()`, `nativePanel = QuickTerminalPanel()`, and `MainTerminalWindow.shared.show()`. Cmd+Ctrl+M is only registered as a global hotkey when the mode includes the main window. Changing the mode in Settings requires a restart to apply.

## Session restart & dangerous mode (v1.2)

`ClaudeBackend.restart(resume:)` SIGTERMs the child (SIGKILL escalation after
1.5 s), then `processTerminated` — seeing the `isRestarting` flag — broadcasts
a full terminal reset (`ESC c`) to all subscribers and respawns instead of
posting the dead-session notification. Subscribers (panel, main window,
opus-attach clients) never detach.

`skipPermissionsActive` is per-app-run state on `ClaudeBackend`, seeded from
the `opus.skipPermissions` default. The shield button in
`TerminalContainerView` flips it via `toggleSkipPermissions()`, which restarts
with `--resume <session-id>` so the same conversation reopens with the new
permission mode. The id comes primarily from `ClaudeBackend.currentSessionId`
(Lot 3, Task 6): Opus mints it itself as `--session-id` on a fresh spawn, or
records it as-is for an explicit `.resume(sessionId:)` — either way Opus
already KNOWS the id, since it's either the one it chose or the one it was
told, no disk lookup needed. `ClaudeSessionLocator` only runs as a fallback,
for the single case where Opus doesn't know the id up front: a
`--continue`-launched session (`currentSessionId == nil`, since claude, not
Opus, picked the id). There it encodes the cwd into Claude Code's
project-dir name (every non-alphanumeric → `-`; older dot-keeping encoding
as fallback), then takes the most recently modified UUID-named `*.jsonl` in
`~/.claude/projects/<encoded>/`. No session found → `--continue` fallback →
worst case the existing "Session ended" overlay.

Right-clicking the shield opens a menu of `OpusPermissionMode` presets (`--permission-mode` values, e.g. `plan`/`acceptEdits`); the shield's own `--dangerously-skip-permissions` toggle always wins when both are active.

## Spawn environment

`SpawnEnvironment.make` builds the child process env: forces `TERM`/`COLORTERM`/`LANG`, guarantees `/usr/bin:/bin:/usr/sbin:/sbin` are on `PATH` (SwiftTerm's default env omits it), and strips inherited Claude Code session markers (`CLAUDECODE`, `CLAUDE_CODE_SESSION_ID`, etc.) so a spawned `claude` isn't mistaken for a nested child session, which would silently disable transcript persistence and break `--resume`.

## PTY ownership

`SwiftTerm.LocalProcess` is the canonical PTY owner. Opus extends it with a `Mirror`-based reflection trick to access the master FD (`.childfd`), enabling out-of-band resize via `ioctl(TIOCSWINSZ)` + `kill(pid, SIGWINCH)`. This is fragile across SwiftTerm versions, if a release breaks `.childfd`, look for the equivalent property and update both `ClaudeBackend.setPrimarySize` and `PrivateTerminalTab.sizeChanged`.

## Socket protocol

Unix domain socket at `/tmp/opus.sock`. Client (`opus-attach`) flow:

1. Connect.
2. Send the 9-byte control prefix `ESC O p u s <colsHi> <colsLo> <rowsHi> <rowsLo>`.
3. Stream raw stdin bytes; receive raw stdout bytes. No framing on the data plane.
4. On every local `SIGWINCH` (via self-pipe), re-send the 9-byte control prefix with new dimensions.

Server scans the leading bytes of every chunk for the magic prefix; matched chunks drive a `setPrimarySize` instead of being forwarded to the child PTY.

## Attachments

`AttachmentInput` reads local file URLs before raw PNG, TIFF or JPEG data and finally text. Finder can advertise an icon and a display name for the same file. The global shortcut uses a fixed AppleScript to read a foreground Finder selection, leaving the clipboard intact. A permission failure stops the action and explains how to copy and paste instead. Both window hosts and the SwiftTerm context menu use the same routing. Plain text keeps its normal paste behaviour. A shell or custom preset gets shell-quoted file paths.

A private `TabPane` owns its `AttachmentDraft`. The two views of a shared backend share a draft. A drop targets the split beneath the pointer and disarms broadcast. Preparation is serial per draft, off the UI thread, with an entry id guarding late results after removal or restart. The shelf reserves 66 points only while populated. A click opens Quick Look through the terminal's responder chain. The Artifacts drawer continues to own Quick Look when its table has focus.

The first unmodified Return inserts a ready draft into one PTY without submitting. Repeats of that key stay consumed until the next press. One bracketed paste per image lets Codex recognise a local file URL and Claude recognise a plain path. ImageIO writes PNGs for raw clipboard data and incompatible formats. Whitespace, quotes and control characters in photo paths trigger a temporary copy with a simple name. Remaining references are JSON-quoted paths in a separate text paste. A custom Send template applies to the draft's references. Cmd+click recognises those quotes, shell escapes and local file URLs, resolving relative paths from the pane's launch directory including a delegated Codex workspace.

`AVAssetImageGenerator` honours the preferred track transform. Samples cover the first 95 percent of the clip to avoid seeking past the last frame. At most six JPEGs with a maximum side of 1600 pixels limit decoding and disk use. The filenames carry actual sample times. The prompt names the folder and individual files so the agent can choose which images to read. A failed seek leaves the remaining samples usable. If decoding fails entirely, Opus keeps the metadata and the original path. No model or external encoder participates.

`AttachmentStorage` owns one private temporary directory per prepared item. Dropping the last reference deletes uninserted files. The TUI may open a pasted path later, so inserted files are pruned on first use in a subsequent process once older than 24 hours.

Run the visual check with an existing output folder in `OPUS_RENDER_PROBE` and `swift test --disable-sandbox --filter RenderProbeTests.testRenderAttachments`. The default fixtures are synthetic. Place a decodable movie named `Walkthrough.mov` there to exercise AVFoundation and check the extracted frames, frame rate and audio metadata.

## Reading mode

Both windows route Cmd+Shift+R and the book button to `TerminalContainerView`. Each tab remembers its choice in memory. An overlay covers the active terminal or split, with the selected pane's conversation and its own draft. The terminal area suspends child resizing until the overlay closes. A visible left drawer shows a read-only snapshot of SwiftTerm's live grid. Narrow windows leave that drawer closed until Cmd+Shift+C. Esc, clicking the snapshot or a request for input clears the mode and returns focus to the terminal. The avatar state drives attention and the working footer. Recognizable TUI menu prompts also return control when there is no corresponding hook or rollout event.

Each `TabPane` owns one `ReadingFeed` shared by reading mode and the reply drawer. It reads the pane's journal on a utility queue. `ReadingHistory` walks backwards by whole turns, initially twelve, then follows appended complete JSONL records by byte offset. Claude tool calls invalidate earlier commentary. Codex shares the drawer's `CodexRollout` completion rules and groups steering messages with the original prompt. Both views inherit `ConversationView`, which keeps unchanged rows, uses the drawer's `ReplyPresentation` for each answer and preserves the scroll position when prepending history. Return uses the same delayed submit as the bridge. Pending attachments go through the shelf's insert step first.

## Reply and Artifacts drawers

Cmd+Shift+C opens the focused pane's conversation at the bottom. The drawer reuses the loaded turns and cursor, with its own scroll position. Scrolling up pauses following until the user returns to the bottom or reopens the drawer. Copy buttons use each answer's original blocks. A media notification may arrive before the final transcript line. The drawer shows that answer immediately and reconciles it with its turn when the journal catches up. `ReplyReader` still checks the current turn for older Claude hooks without answer text. For Codex, the history reads the file already claimed by `CodexBridge`, including turns from before a resume.

Cmd+Shift+A aggregates the tab's panes. Claude hooks and changes to a Codex rollout trigger incremental reads while Artifacts is open. `CodexArtifactExtractor` carries the directory and pending tool calls between reads. It takes paths from patch headers and shell commands and scans assistant messages for files and web links. A tool result prompts a second check because a file can appear after the call was logged. Both agents share `ArtifactClassifier`, which checks hidden and sensitive paths including symlink targets.

`ReplyPresentation` keeps the source blocks for copying. It resolves local references outside fenced code against the answer's directory on a utility queue. The two-second refresh reuses the same views whenever text and directory match. ImageIO, AVFoundation, Core Graphics and Quick Look produce previews off the main thread. An in-memory cache checks file size and modification date on reuse. Playback uses a local AVPlayerView with external references disabled and stops on dismissal or answer change. The shelf, reply cards and Artifacts use the shared Quick Look panel.

Set `OPUS_RENDER_PROBE` to an existing output folder and run `swift test --disable-sandbox --filter RenderProbeTests.testRenderMediaReplies` for the three synthetic drawer captures and the two reading mode captures (`reading-claude.png` and `reading-codex.png`). Use `--filter RenderProbeTests.testRenderConversationDrawer` for `conversation-drawer.png` showing the two latest turns. Only the media test uses `ffmpeg` when available to encode the sample. If encoding or decoding is unavailable it supplies the synthetic first frame directly.

## Codex tabs and the delegation bridge

Both hosts route Cmd+Shift+T and the tab strip's `+` menu through `TerminalContainerView.spawnNewTab`. A `PrivateTerminalTab` with a `CodexLaunch` uses its own SwiftTerm PTY and the normal login shell environment. A manual tab runs `exec codex` in the configured working directory, independently of the shared preset. Cmd+K in a Codex tab opens `codex resume --all` in a new tab. Resume from a copied id resolves a UUID and runs `codex resume <uuid>`. A restart discards the resume target and first prompt. A split starts a manual Codex session.

Codex panes never enter ClaudeStateStore's pid, pending-spawn or session maps. They pass TUI cursor controls through, ignore Claude bell handling and show a path-drawn terminal robot in the avatar slot. Switching to Codex clears the Claude status figures and rebinds open drawers to the selected tab. Claude's shared backend, event socket and Terminal.app mirror remain independent.

`OpusBridgeKit` exchanges newline-delimited JSON over the owner-only `/tmp/opus-bridge.sock`. The client sends `askGPT` for `ask --gpt`, so an older server rejects the request. `BridgeCoordinator` opens the tab with `activate: false` and passes one shell-quoted argument after `--`. `opus.codexApproval` defaults to `never` and `opus.codexSandbox` to `read-only`. Settings also offers `on-request`, `untrusted` and `workspace-write`. These choices apply only to delegated launches. The bridge returns `accepted` with an Opus handle before Codex assigns the thread UUID. `reply` and `ask --to` route by this handle.

`opus-attach` resolves the caller's current directory or `--cd` override to an absolute path. Both ends check that it is a directory. The server uses this same path for the shell's `cd` and rollout identification. `--write` selects `workspace-write` for the new process without changing preferences. Follow-ups share that process and its sandbox. Restarting keeps the workspace and drops the override.

`CodexRolloutLocator` records the time just before spawn. The TUI closes the rollout between appends, so the locator looks under `$CODEX_HOME/sessions` (normally `~/.codex/sessions`) in the local launch day and, across midnight, the current day. It filters by local filename time, then checks the absolute `session_meta.timestamp`, thread UUID, `codex-tui` originator and canonical working directory. The TUI can report `source: "vscode"`. Several user messages may carry instructions before the task. Delegation requires a complete user message equal to the task in the first turn. Incomplete files are retried. A lock protects claims across concurrent tabs, and each tab pins its match. Identical simultaneous tasks in the same workspace have no unique prompt discriminator, so their assignment can depend on discovery order. Opus leaves Codex's `notify` program untouched.

After 15 seconds without a recorded turn start the bridge asks the caller to inspect the tab. `opus.codexRollouts` stores the last 100 handle-to-file mappings for closed tabs.

Manual tabs claim the first free TUI rollout in filename order after launch in their working directory. Pending delegated prompts have priority. File claims use canonical paths and stay with the live pane. Two manual tabs opened together in the same workspace can only be distinguished by discovery order.

An explicit resume searches by thread UUID, starting with the creation day encoded in UUIDv7 and adjacent days, with a single filename search for older records. The native `resume --all` picker exposes no selected id. An FSEvents stream watches the sessions tree until an unclaimed older rollout starts a new turn. Picking threads simultaneously outside Opus can make this heuristic ambiguous. An explicit id avoids the ambiguity. Resume reads at most the last MiB initially and ignores starts from before the launch so old completions never trigger attention.

Each Codex pane owns one `CodexBridge` and one rollout cursor. A utility queue polls every 400 ms while working or waiting for a bridge answer, every second otherwise, and on request. Reads start at the last byte offset and retain partial lines. Only recorded questions and approvals can raise the waiting state. The avatar returns to work on a recorded response, rests after an abort and shows completion until seen. A split tab reports its strongest pane. Selecting the tab reveals the pane needing attention.

The menu and Dock use the same priority across both CLIs, waiting, working, done, then idle. Claude wins equal priorities so the character stays stable across refreshes. The Dock shows pending attention under the existing bell preference and visibility rules. Codex never sends a Claude notification. The robot uses only paths and shares the tab animation clock and reduced motion setting. To render all four comparisons with Claude on the left, run `mkdir -p .build/avatar-probe` then `OPUS_RENDER_PROBE="$PWD/.build/avatar-probe" swift test --disable-sandbox --filter RenderProbeTests.testRenderCodexAvatars`.

`CodexRollout` tracks `event_msg.task_started` through the matching `task_complete`. It returns `last_agent_message`, falling back to final assistant text. A request to an existing tab checks rollout identity, process identity and keyboard focus before pasting to that pane and submitting Return. An idle follow-up reserves a fresh start. Steering retains the active turn id and adds a waiter. The first terminal result in a read completes existing waiters even if a subsequent manual turn also arrived. A startup dialog or recorded approval blocks submission. Aborts and closed panes fail the wait. Client timeouts leave the tab open.

## Events socket (Claude Code hook bus)

Separate Unix domain socket at `/tmp/opus-events.sock`, one-directional and connection-per-line (not a persistent duplex pipe like the data socket above). `HookSettingsWriter` injects six pure-observer hooks into every spawned `claude` via `--settings opus-hooks.json`; each fires `opus-attach event <Name>`, which forwards claude's own hook stdin JSON (newline-compacted to one line) to the socket and exits. `EventSocketServer` reads each connection to EOF, splits on `0x0A`, and hands each line to `OpusClaudeEvent.parse` — a line that doesn't decode into a known event/shape is dropped silently, never crashes Opus. Parsed events post `.opusClaudeEvent` on the main queue, which `ClaudeStateStore` consumes to drive tab-bar dots and `ClaudeAttention`'s notification precision.

## Cursor visibility filter

Claude Code's TUI emits `\e[?25l` to hide the cursor while it owns the screen. Inside the SwiftTerm panel that makes the input caret disappear, which is unacceptable in an input field. For Claude panes we strip both `\e[?25l` and `\e[?25h` from the incoming byte stream (`QuickTerminalPanel.stripCursorVisibilityToggles`). The Terminal.app side gets the raw stream, its native terminal handles cursor visibility correctly.

## Appearance pipeline

`QuickTerminalPanel` builds a layered visual stack:

```
NSPanel.contentView
└── NSVisualEffectView (blur)
    ├── NSImageView (background image, hidden unless mode == image)
    ├── NSView (tint, layer.backgroundColor depends on mode)
    └── TerminalContainerView
```

`applyAppearance()` reads `OpusPreferences.appearanceMode` (default / transparent / tint / image) and toggles:

- Blur `state` (`.active` for default + tint, `.inactive` for transparent + image).
- Tint layer color (default RGBA `(0.04, 0.05, 0.07, 0.55)`; custom user RGBA for tint mode; floor `(0, 0, 0, 0.25)` for image mode to keep terminal text readable).
- Image view visibility + content.

Observed via `Notification.Name.opusPreferencesDidChange` so changes apply live without restart.

## Settings persistence

`OpusPreferences` exposes typed accessors backed by `UserDefaults.standard`. Keys are namespaced under `opus.*`:

| Key | Type | Default |
|---|---|---|
| `opus.initialCommandPreset` | `OpusInitialCommandPreset` (claude/shell/custom) | `claude` |
| `opus.customCommand` | String | "" |
| `opus.workingDirectory` | String | `~` (home) |
| `opus.displayMode` | `OpusDisplayMode` (nativeAndPanel/panelAndMain/panelOnly/mainOnly) | `nativeAndPanel` |
| `opus.onboardingShown` | Bool | `false` |
| `opus.appearanceMode` | String (default/transparent/tint/image) | `default` |
| `opus.appearanceTintRGBA` | `[Double]` (4 components) | `[0.04, 0.05, 0.07, 0.55]` |
| `opus.appearanceImagePath` | String? | `nil` |
| `opus.panelGeometry.display<DisplayID>` | `["width": Double, "height": Double]` | — |
| `opus.skipPermissions` | Bool | `false` |
| `opus.permissionMode` | `OpusPermissionMode` (default/plan/acceptEdits) | `default` |
| `opus.resumeLastConversation` | Bool | `false` |
| `opus.confirmRestart` | Bool | `true` (absent key = ask) |
| `opus.fontName` | String | "" (system default) |
| `opus.fontSize` | Double | `14` |
| `opus.recentProjects` | `[String]` | `[]` |
| `opus.notifyOnBell` | Bool | `true` (absent key = on) |
| `opus.panelPinned` | Bool | `false` |
| `opus.scrollbackLines` | Int | `10_000` (clamped 1,000–200,000) |
| `opus.editorCommand` | String | `code -g {target}` (`{target}` → `path` or `path:line`) |
| `opus.contextLimitTokens` | Int | `1_000_000` (clamped 10,000–2,000,000) — the transcript carries no context-window metadata, so ContextMeter's limit is this pref, not a derived value (see `ContextMeter.resolveLimit`) |
| `opus.sendToClaudeTemplate` | String | `{clipboard}` (v1.6) — payload template for the Cmd+Ctrl+S "send to Claude" hotkey; `{clipboard}` is substituted verbatim, a template missing the placeholder gets the clipboard appended on its own line instead of silently dropped (`AppDelegate.composeSendPayload`) |

Panel size is keyed by `CGDirectDisplayID` (via `NSScreen.deviceDescription["NSScreenNumber"]`) so two physically distinct monitors with identical pixel dimensions don't share one entry.

## macOS 14+ NSPanel gotchas

- `[.canJoinAllSpaces, .moveToActiveSpace]` together **deadlocks** the panel init. Use `.canJoinAllSpaces + .stationary + .transient + .fullScreenAuxiliary`.
- `animationBehavior` must be `.none` — macOS otherwise overrides the custom CA slide animation.
- `tabbingMode = .disallowed` — prevents the macOS automatic window-tab UI from appearing on terminal titles.
- Show via `orderFrontRegardless() + makeKey()` (not `makeKeyAndOrderFront`) to avoid switching Spaces.

## NSSplitView pitfalls

- Negative `cols`/`rows` arrive in `sizeChanged` during the first layout pass on a freshly-inserted pane. Guard `newCols > 0, newRows > 0` and skip — the next pass produces valid values.
- `arrangedSubviews` mutations don't auto-redistribute. Call `adjustSubviews()` after any insert/remove/replace.
- Removing order: `removeArrangedSubview(view)` → `view.removeFromSuperview()` → `adjustSubviews()`.

## AZERTY keyboard support

Letter shortcuts (`T`, `W`, `D`, `C`, `V`) match by `charactersIgnoringModifiers` (letters are layout-stable). Digit shortcuts (`Cmd+1..9`) match by `event.keyCode` because AZERTY puts digits behind Shift — character matching fails there.

## Hotkeys

Global hotkeys are registered via Carbon `RegisterEventHotKey`:

| Hotkey | ID | Action |
|---|---|---|
| Cmd+Ctrl+T | 1 | Toggle quick-terminal panel (when displayMode includes panel) |
| Cmd+Ctrl+M | 2 | Toggle main window (only registered when displayMode includes main) |
| Cmd+Ctrl+R | 3 | Restart the focused session in place |
| Cmd+Ctrl+S | 4 | Stage the Finder selection or paste clipboard contents into the active Claude or Codex pane. A hidden panel or main window can receive the shortcut in any display mode. |

The dispatcher in `hotkeyCallback` reads the `EventHotKeyID.id` and routes accordingly.

Cmd+Shift+P (prompt palette) and Cmd+Shift+T (todo drawer) are NOT Carbon hotkeys — they're local `NSEvent` keyDown monitors scoped to each window (`QuickTerminalPanel.handleKeyEvent` / `MainTerminalWindow.handleKey`), same as every other Cmd+letter/Cmd+Shift+letter shortcut in this app. Only the four hotkeys above need to fire while Opus isn't the frontmost app, hence Carbon.

## Footprint

| | Idle | With Claude running |
|---|---|---|
| Opus.app RSS | ~98 MB | n/a (child is its own process) |
| opus-attach RSS | ~6 MB | per Terminal.app session |
| Bundle size | ~3.2 MB | — |
