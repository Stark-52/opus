// TerminalContainerView: owns the tabs/panes/splits, the toolbar and the status rail.
// Hosts (QuickTerminalPanel, MainTerminalWindow) embed this view and forward
// key events / window callbacks via the TerminalContainerHost protocol.
//
// Task 12: new class introduced, NOT yet used by QuickTerminalPanel.
// Task 13: QuickTerminalPanel swaps its inline state for an embedded instance.
// Task 14: MainTerminalWindow embeds it too.

import AppKit
import SwiftTerm
import Darwin
import OpusArtifactsKit

protocol TerminalContainerHost: AnyObject {
    var hostWindow: NSWindow? { get }
    /// Called when the user wants to spawn a Terminal.app mirror of the
    /// shared session. Host may no-op (Standalone pairing, MainTerminalWindow).
    func openInTerminalRequested()
    /// The host's own entries for the toolbar's "⋯" menu (pin, open in
    /// Terminal), listed first. The main window has none.
    func chromeMenuItems() -> [NSMenuItem]
}

final class TerminalContainerView: NSView, TerminalViewDelegate {
    weak var host: TerminalContainerHost?

    private var terminalArea: NSView!
    private let shelf = AttachmentShelf(frame: .zero)
    private var attachmentReturn = AttachmentReturn()
    private var shelfHeight: NSLayoutConstraint!
    var previewURL: URL?
    var previewFromReply = false
    /// Layout A's toolbar: the tabs on the left, the buttons on the right.
    private var topBar: ChromeBar!
    private var tabStrip: ChromeTabStrip!
    private var buttonBar: ChromeButtonBar!
    /// The bars' layout on screen, and the constraints that hold it, which a
    /// change of the setting replaces (see ChromeArrangement).
    private var chromeLayout: ChromeLayout = .toolbarAndStatus
    private var chromeConstraints: [NSLayoutConstraint] = []
    /// The bottom bar and what it shows: memory, context, usage. See
    /// ChromeStatusView, fed by applyContextMeterResult, refreshUsage and
    /// refreshMemory.
    private var bottomBar: ChromeBar!
    private var statusBar: ChromeStatusView!
    /// The latest context reading, for the status bar's tooltip; nil with
    /// no data. Kept so `refreshTabBarStates`, which fires on every activity
    /// change, can recompose the tooltip without redoing the context math.
    private var contextTokens: (tokens: Int, limit: Int)?
    /// The active pane's activity, for the tooltip's middle line.
    private var activeActivity: PaneActivity = .idle
    /// The plan's running usage windows, for the tooltip.
    private var usageWindows: [UsageWindow] = []
    private var findBar: FindBarView?
    private var lastSearchTerm = ""

    // Cockpit (Lot 3, Task 4) — context-window burn meter, see the MARK
    // section near the bottom of this file for the timer/read/parse pipeline.
    private var contextMeterTimer: Timer?
    /// Bumped on every `refreshContextMeter()` call — see that function's
    /// doc comment for the staleness guard this enables.
    private var contextMeterGeneration = 0

    private var replyDrawer: ReplyDrawerView!
    private var drawerDock: DrawerDock?
    private var artifactsDrawer: ArtifactsDrawerView!
    private var replyDrawerTimer: Timer?
    private var replyDrawerGeneration = 0
    private var replyDrawerRefreshInFlight = false
    private var artifactsGeneration = 0
    private var artifactsRefreshInFlight = false
    /// One read offset per session, because a tab can hold several panes
    /// (Cmd+D) and the drawer aggregates all of them into one list. A single
    /// offset would have every session resuming from another session's
    /// position in its own file.
    private var artifactsOffsets: [String: UInt64] = [:]
    /// The session set the drawer is currently showing. When the active tab's
    /// set changes, everything resets: a tab is the unit here, and its
    /// artifacts do not carry over to another tab's.
    private var artifactsSessionIds: Set<String> = []



    // Cockpit (Lot 3, Task 5) — Cmd+click file[:line] references. The
    // returned monitor token must be retained (AppKit invalidates/drops an
    // unretained one), same as MainTerminalWindow.keyMonitor. Never removed
    // — see the class-level doc comment above: a TerminalContainerView
    // lives for the app's lifetime, same as every NotificationCenter
    // observer registered in init below.
    private var commandClickMonitor: Any?
    /// Plain click in Claude Code's input → arrow keys (see PromptClick).
    private var promptClickMonitor: Any?
    /// Two-finger swipe over the terminal → a drawer that follows it.
    private var swipeMonitor: Any?
    private var swipeTracker = DrawerSwipeTracker()
    /// The drawer the swipe in progress moves, once the dock was told.
    private var swipeTarget: DrawerGeometry.Occupant?

    // Cockpit (Lot 3, Task 7) — broadcast input to every pane of the ACTIVE
    // tab. See the MARK section near `broadcast(data:)` below for the full
    // routing/arming story.
    /// When armed, every keystroke typed into any pane of the ACTIVE tab is
    /// written to EVERY pane of that tab, not just the one the user is
    /// looking at. Always scoped to whichever tab was active at arm time —
    /// switching tabs, closing a pane, or splitting all disarm first (see
    /// `switchTab`/`closePane`/`splitActivePane`), so `broadcastArmed ==
    /// true` is an invariant that always means "the CURRENT active tab's
    /// panes are bordered and receiving broadcast input," never a stale tab
    /// left over from before a switch.
    private(set) var broadcastArmed = false { didSet { refreshBroadcastBorders() } }

    /// Icy-cyan brand color — same token as `OpusSplitView.dividerColor` —
    /// at a much louder 0.8 alpha (the divider's own 0.30 is meant to be
    /// subtle; this needs to read as an unmistakable state change).
    private static let broadcastBorderColor = OpusTheme.cyan.withAlphaComponent(0.8).cgColor

    private var readingTabs: [Bool] = []
    private var reader: ReadingView?
    private weak var readingPane: TabPane?
    private var readingTimer: Timer?
    private var readingFeed: ReadingFeed?
    private var tabs: [NSView] = []
    private var tabPanes: [[TabPane]] = []
    private var tabActivePaneIndex: [Int] = []
    private var tabTitles: [String] = []
    private var activeTabIndex: Int = 0

    // Pane ↔ Claude session association (Lot 3, Task 2 — heuristic v1) used
    // to be tracked HERE, per-container. Fix round 1 (Task 2) moved it into
    // `ClaudeStateStore` as a single global registry shared by every
    // TerminalContainerView (panel and main window alike) — two independent
    // per-container FIFOs let one container silently steal a SessionStart
    // hook meant for a pane spawned in the OTHER container, leaving the
    // robbed pane permanently `.idle` with no recovery. See the doc comment
    // on `ClaudeStateStore.paneSessionIds`/`pendingSpawns` for the full
    // story (including the still-accepted, much narrower same-second-burst
    // race).
    //
    // Task 6 made binding DIRECT-FIRST: this container knows a private
    // pane's session id the instant it's minted, and binds it immediately
    // (`bindKnownSession`, called right after every `pane.start()`, and
    // again on every private-pane restart inside `PrivateTerminalTab.restart()`
    // itself — see that method) instead of waiting on a hook. The shared
    // pane's known id arrives via `sharedBackendDidSpawn`'s notification
    // userInfo. `recordPendingSpawn` + the SessionStart-hook FIFO
    // (`ClaudeStateStore.bindOldestPendingSpawn`) is now a FALLBACK,
    // exercised only when a spawn's id is genuinely unknown up front (a
    // `.continueMostRecent` shared-backend launch). Either way, this
    // container only holds thin glue: register/bind a pane at spawn time,
    // and look its bound session up via
    // `ClaudeStateStore.shared.sessionId(forPaneToken:)` wherever display
    // state or a notification decision needs it.

    /// True when this container is the tab-0 broadcast subscriber. Both the
    /// panel AND MainTerminalWindow pass `true` here (see MainTerminalWindow's
    /// setupContent) — tab 0 is shared across every Opus surface, Terminal.app
    /// mirroring included; there is no "fully private tab 0" mode anymore
    /// (that was true pre-v1.1, before the panelAndMain rework). `false` is
    /// unused by any current call site but kept as an escape hatch: the ⋯
    /// menu's bypass and permission-mode entries are still gated on it.
    private let useSharedTab0: Bool

    init(frame: NSRect, useSharedTab0: Bool) {
        self.useSharedTab0 = useSharedTab0
        super.init(frame: frame)
        wantsLayer = true
        buildSubviews()
        bootstrapFirstTab()
        readingTabs.append(OpusPreferences.shared.startInReadingMode)
        // Fix round 2 (v1.4.1): sync the tab bar / context meter / terminal-
        // area constants to the real (single-tab) state right away.
        // updateTabIndicator() is otherwise only ever invoked by
        // switchTab(to:), which never runs for a session that starts and
        // stays on tab 0 — the app's PRIMARY usage mode — so without this
        // call the buildSubviews() defaults below would be the ONLY values
        // that ever apply for that entire session.
        updateTabIndicator()
        registerForDraggedTypes(AttachmentInput.mediaTypes)
        NotificationCenter.default.addObserver(self, selector: #selector(attachmentsChanged(_:)),
                                               name: AttachmentDraft.changed, object: nil)
        refreshAttachments()
        NotificationCenter.default.addObserver(
            self, selector: #selector(preferencesDidChange),
            name: .opusPreferencesDidChange, object: nil
        )
        // Cockpit (Lot 3, Task 2): every container (panel and main window
        // alike, regardless of useSharedTab0) tracks pane↔session binding
        // and reacts to activity changes so its own tab bar's dots stay
        // live. Not removed in a deinit — this class has none today, and in
        // practice a TerminalContainerView lives for the app's lifetime
        // (nativePanel / MainTerminalWindow.shared are effectively
        // singletons), same as every other observer registered in this init.
        NotificationCenter.default.addObserver(
            self, selector: #selector(claudeEventReceived(_:)),
            name: .opusClaudeEvent, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(paneActivityChanged),
            name: .opusPaneActivityChanged, object: nil
        )
        // Cockpit (Lot 3, Task 5): Cmd+leftMouseDown → try to open a
        // file[:line] reference under the click. A LOCAL monitor sees the
        // event before AppKit dispatches it into the responder chain, so
        // returning nil here fully suppresses SwiftTerm's own mouseDown
        // (no text selection / caret placement happens for a click that
        // opened a file). Returning the event unchanged when nothing
        // resolved lets normal Cmd+click-through-to-selection behavior
        // proceed exactly as before this feature existed.
        commandClickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] ev in
            guard let self, ev.window === self.window, ev.modifierFlags.contains(.command) else { return ev }
            return self.handleCommandClick(at: ev.locationInWindow) ? nil : ev
        }
        // A plain single press: never swallowed, so SwiftTerm still focuses
        // the pane and starts its selection; it also moves Claude Code's
        // cursor when it landed in the input. On the press, as a text field
        // places its caret: a drag that follows still selects, since
        // SwiftTerm keeps a selection through output.
        promptClickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] ev in
            guard let self, ev.window === self.window else { return ev }
            let isPlain = ev.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
            if isPlain, ev.clickCount == 1 { self.handlePromptClick(at: ev.locationInWindow) }
            return ev
        }
        // Gestures with phases only (trackpad, Magic Mouse): a wheel's
        // notches have none and always reach the terminal.
        swipeMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] ev in
            guard let self, ev.window === self.window else { return ev }
            return self.handleSwipe(ev) ? nil : ev
        }
        if useSharedTab0 {
            NotificationCenter.default.addObserver(
                self, selector: #selector(sharedBackendDidTerminate(_:)),
                name: .claudeBackendDidTerminate, object: nil
            )
            NotificationCenter.default.addObserver(
                self, selector: #selector(sharedBackendDidSpawn(_:)),
                name: .claudeBackendDidSpawn, object: nil
            )
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    // MARK: Layout (new — container-specific)

    private func buildSubviews() {
        // The container fills its host (the panel's blur, the main window's
        // content); the bars span it edge to edge and the terminal keeps the
        // panel's padding inside it. Which bar holds what is the layout
        // setting's (see ChromeArrangement).
        let area = NSView()
        addSubview(area)
        area.clipsToBounds = true
        terminalArea = area

        let top = ChromeBar(edge: .minY)
        let tabs = ChromeTabStrip(frame: .zero)
        tabs.onSwitch = { [weak self] index in self?.switchTab(to: index) }
        tabs.onNewCodexTab = { [weak self] in self?.spawnNewTab(codex: .interactive) }
        tabs.onResumeCodex = { [weak self] id in self?.spawnNewTab(codex: .resume(id)) }
        tabs.onNewTab = { [weak self] in _ = self?.spawnNewTab() }
        tabs.onNewCodeModeTab = { [weak self] in _ = self?.spawnNewTab(codeMode: true) }
        let buttons = ChromeButtonBar(frame: .zero)
        buttons.onRead = { [weak self] in self?.toggleReading() }
        buttons.onCopy = { [weak self] in self?.toggleReplyDrawer() }
        buttons.onArtifacts = { [weak self] in self?.toggleArtifactsDrawer() }
        buttons.onKeychain = { SecretsPanel.shared.toggle() }
        buttons.moreMenu = { [weak self] in self?.makeMoreMenu() ?? NSMenu() }
        let bottomBand = ChromeBar(edge: .maxY)
        let status = ChromeStatusView(frame: .zero)
        topBar = top
        tabStrip = tabs
        buttonBar = buttons
        bottomBar = bottomBand
        statusBar = status
        shelfHeight = shelf.heightAnchor.constraint(equalToConstant: 0)
        shelf.onInsert = { [weak self] in self?.insertAttachments() }
        shelf.onRemove = { [weak self] id in self?.activePane?.attachments.remove(id) }
        shelf.onPreview = { [weak self] url in
            self?.previewFromReply = false
            self?.previewAttachment(url)
        }
        applyChromeLayout(OpusPreferences.shared.chromeLayout)
        shelfHeight.isActive = true

        // Drawers lie over the terminal between the two bars, flush with the
        // container's edges, and are added after everything they cover.
        let drawer = ReplyDrawerView(frame: .zero)
        drawer.translatesAutoresizingMaskIntoConstraints = false
        drawer.isHidden = true
        addSubview(drawer)
        // Held rather than activated anonymously: DrawerDock animates this
        // constant between 0 (showing) and minus the drawer's width (parked
        // off the left edge), which is what makes opening a slide. Copy sits
        // on the left, where a swipe to the right pulls it in.
        let drawerLeading = drawer.leadingAnchor.constraint(equalTo: leadingAnchor)
        let drawerWidth = drawer.widthAnchor.constraint(
            equalToConstant: OpusPreferences.shared.drawerWidth(for: .reply))
        NSLayoutConstraint.activate([
            drawer.topAnchor.constraint(equalTo: top.bottomAnchor),
            drawerLeading,
            drawerWidth,
            drawer.bottomAnchor.constraint(equalTo: area.bottomAnchor)
        ])
        drawer.onPreview = { [weak self] url in
            self?.previewFromReply = true
            self?.previewAttachment(url)
        }
        drawer.onDismiss = { [weak self] in
            guard let self, self.previewFromReply else { return }
            self.previewFromReply = false
            self.dismissAttachmentPreview()
        }
        replyDrawer = drawer

        // Artifacts drawer (Task 8), second occupant of the dock, built
        // before `DrawerDock` so the dock has a view for every occupant.
        let artifactsDrawerView = ArtifactsDrawerView(frame: .zero)
        artifactsDrawerView.translatesAutoresizingMaskIntoConstraints = false
        artifactsDrawerView.isHidden = true
        addSubview(artifactsDrawerView)
        let artifactsTrailing = artifactsDrawerView.trailingAnchor.constraint(
            equalTo: trailingAnchor)
        let artifactsWidth = artifactsDrawerView.widthAnchor.constraint(
            equalToConstant: OpusPreferences.shared.drawerWidth(for: .artifacts))
        NSLayoutConstraint.activate([
            artifactsDrawerView.topAnchor.constraint(equalTo: top.bottomAnchor),
            artifactsTrailing,
            artifactsWidth,
            artifactsDrawerView.bottomAnchor.constraint(equalTo: area.bottomAnchor)
        ])
        artifactsDrawer = artifactsDrawerView

        // One grabbable strip per drawer, pinned to its inner edge (the one
        // facing the terminal) and sized in points, installed AFTER both
        // drawers so it sits above
        // them in z-order and wins the hit test. The drag reports a proposed
        // width continuously; on mouse up preferences store it, once:
        // persisting every frame would fire the preferences-changed
        // notification dozens of times per gesture.
        for (occupant, view) in [(DrawerGeometry.Occupant.reply, drawer as NSView),
                                 (.artifacts, artifactsDrawerView as NSView)] {
            let side = DrawerGeometry.side(for: occupant)
            let handle = DrawerResizeHandle(
                side: side,
                proposeWidth: { [weak self] proposed in
                    self?.drawerDock?.setWidth(proposed, for: occupant)
                },
                commit: { [weak self] in
                    guard let self, let dock = self.drawerDock else { return }
                    OpusPreferences.shared.setDrawerWidth(
                        dock.currentWidth(for: occupant), for: occupant)
                })
            addSubview(handle)
            NSLayoutConstraint.activate([
                side == .trailing
                    ? handle.leadingAnchor.constraint(equalTo: view.leadingAnchor)
                    : handle.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                handle.widthAnchor.constraint(
                    equalToConstant: DrawerResizeHandle.thickness),
                handle.topAnchor.constraint(equalTo: view.topAnchor),
                handle.bottomAnchor.constraint(equalTo: view.bottomAnchor)
            ])
        }

        drawerDock = DrawerDock(
            panels: [
                .reply: DrawerDock.Panel(
                    view: drawer, offset: drawerLeading, width: drawerWidth, side: .leading),
                .artifacts: DrawerDock.Panel(
                    view: artifactsDrawerView, offset: artifactsTrailing,
                    width: artifactsWidth, side: .trailing)
            ],
            widthProvider: { OpusPreferences.shared.drawerWidth(for: $0) },
            layout: { [weak self] in self?.layoutSubtreeIfNeeded() },
            onChange: { [weak self] occupant in
                guard let self else { return }
                self.buttonBar.activeDrawer = occupant
                self.activePane?.mediaReplies.dismiss()
                if occupant == .reply && self.reader == nil {
                    if !self.openingPreparedReply { self.refreshReplyDrawer() }
                    self.startReplyDrawerTimer()
                } else {
                    self.stopReplyDrawerTimer()
                    self.replyDrawer.stopMedia()
                }

                if occupant == .artifacts {
                    self.refreshArtifacts()
                    // Pay for QuickLook's setup here rather than on the
                    // keypress that wants to use it.
                    self.artifactsDrawer.warmPreviewPanel()
                } else {
                    // Every route out of the artifacts drawer lands here
                    // (the hotkey, the reply drawer taking the dock instead,
                    // anything else DrawerDock ever grows), unlike
                    // toggleArtifactsDrawer, which only covers its own call
                    // site. An open QuickLook preview has no other owner
                    // telling it to close, so it would otherwise float on
                    // over a drawer that's no longer there.
                    self.artifactsDrawer.closePreviewIfOpen()
                }
            })

        layoutSubtreeIfNeeded()
    }

    // MARK: Cockpit — context-window burn meter (Lot 3, Task 4)
    //
    // A 10s Timer, started once this container's view first enters a window
    // (viewDidMoveToWindow — see below) and reads the ACTIVE tab's transcript
    // tail on every fire to update the status bar. In practice it then
    // runs for the app's lifetime: both hosts hide via orderOut/alpha
    // (QuickTerminalPanel's slide-out, MainTerminalWindow's orderOut), never
    // by detaching the view from its window, so `window != nil` stays true
    // and the timer is never stopped again after that first start. Accepted
    // cost — a 10s no-op timer tick isn't worth tracking visibility for. The
    // read + JSON scan happens on a background queue; only the final NSView
    // property writes happen on main.
    //
    // Both TerminalContainerView instances (QuickTerminalPanel's and
    // MainTerminalWindow's) run this independently when both are visible —
    // see the class-level doc comment on `useSharedTab0` for why there are
    // two containers at all. That means up to two independent 32KB tail
    // reads of the SAME transcript file every 10s when both surfaces are on
    // screen simultaneously. Accepted: 32KB every 10s is noise-level disk
    // I/O, each container's bar only ever needs to reflect ITS OWN active
    // tab (which can legitimately differ between the panel and the main
    // window — e.g. panel on tab 0, main window's user-clicked to tab 2),
    // and de-duplicating would mean threading cross-container coordination
    // through for a cost that was never real to begin with.

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            startContextMeterTimer()
            if reader == nil { restoreReading() }
        } else {
            endReading()
            stopContextMeterTimer()
        }
    }

    private func startContextMeterTimer() {
        guard contextMeterTimer == nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            self?.refreshContextMeter()
            self?.refreshUsage()
            self?.refreshMemory()
        }
        timer.tolerance = 2
        contextMeterTimer = timer
        // Fire once immediately rather than leaving the status bar empty for
        // up to 10s after the window appears.
        refreshContextMeter()
        refreshUsage()
        refreshMemory()
    }

    /// The plan's usage windows, from the file the status line command
    /// keeps (see UsageLimits). Account-wide, so read on its own rather than
    /// behind `activeSessionId()`: a tab with no bound session still shows
    /// it. A window whose reset has passed drops out on the next tick.
    private func refreshUsage() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let windows = UsageLimits.current(UsageLimits.read())
            DispatchQueue.main.async {
                guard let self else { return }
                self.statusBar.usage = self.activePane?.isCodex == true ? [] : windows
                self.usageWindows = windows
                self.tabStrip.weekPercent = windows.first { $0.kind == .sevenDay }?.percent
                MenuBarAvatar.shared.reportUsage(windows)
                self.updateStatusRailTooltip()
            }
        }
    }

    /// The memory domains the mod has loaded in the active session (see
    /// MemoryStatus). Read on the rail's timer, on a tab switch and on every
    /// activity change, since a domain loads as a prompt or a tool call lands.
    private func refreshMemory() {
        guard let sessionId = activeSessionId() else {
            statusBar.memory = nil
            return
        }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let label = MemoryStatus.read(sessionId: sessionId)
            DispatchQueue.main.async {
                guard let self, self.activeSessionId() == sessionId else { return }
                self.statusBar.memory = label
            }
        }
    }

    private func stopContextMeterTimer() {
        contextMeterTimer?.invalidate()
        contextMeterTimer = nil
    }

    /// The session id bound to the CURRENTLY ACTIVE tab's active pane: only
    /// the spawn-order-bound id (`sessionId(for:)`) once that pane's
    /// `SessionStart` hook has actually matched it. `nil` otherwise —
    /// including for a not-yet-bound SHARED pane.
    ///
    /// Two consumers as of v1.6 backlog Task 3: the context meter
    /// (`refreshContextMeter`, reading the session's transcript) and the
    /// reply drawer (`refreshReplyDrawer`, reading the session's task list) —
    /// both need exactly the same "which session is the user looking at
    /// right now" answer, so this is the one place that answers it rather
    /// than two independent copies of the tab/pane-index bookkeeping below.
    ///
    /// Fix round 1: this used to fall back to
    /// `ClaudeSessionLocator.mostRecentSessionId(for:)` for an unbound
    /// shared pane. Removed — that locator answers "what's the newest
    /// transcript in this cwd's project dir," which is NOT the same
    /// question as "what's THIS pane's session." A real working directory
    /// routinely has a dozen-plus concurrently live transcripts
    /// (subagents, other Opus surfaces, sessions resumed elsewhere) all
    /// writing into the same project dir, so at cold start (the exact
    /// moment this fallback fired — before the first `SessionStart` hook
    /// lands) "most recently modified" can easily be someone else's
    /// unrelated, still-running session. Showing that session's usage next
    /// to a completely different pane is actively misleading — worse than
    /// showing nothing. No fallback: the bar (and, since Task 3, the
    /// drawer) just stays blank/empty for the few seconds until
    /// `ClaudeStateStore` binds the real id. The reply drawer's empty state
    /// ("No tasks in this session") is this exact same rule applied to a
    /// second surface — see `refreshReplyDrawer`'s doc comment.
    /// The active pane's identity, resolved exactly like `activeSessionId()`
    /// below and kept adjacent to it so the two cannot drift apart and answer
    /// about different panes.
    private func activePaneToken() -> ObjectIdentifier? {
        guard tabPanes.indices.contains(activeTabIndex) else { return nil }
        let idx = tabActivePaneIndex.indices.contains(activeTabIndex) ? tabActivePaneIndex[activeTabIndex] : 0
        let panes = tabPanes[activeTabIndex]
        guard panes.indices.contains(idx) else { return nil }
        return ObjectIdentifier(panes[idx].terminal)
    }

    private func activeSessionId() -> String? {
        guard tabPanes.indices.contains(activeTabIndex) else { return nil }
        let idx = tabActivePaneIndex.indices.contains(activeTabIndex) ? tabActivePaneIndex[activeTabIndex] : 0
        let panes = tabPanes[activeTabIndex]
        guard panes.indices.contains(idx) else { return nil }
        return sessionId(for: panes[idx])
    }

    /// Locate `<sessionId>.jsonl` under `~/.claude/projects/<encoded cwd>/`,
    /// trying both of `ClaudeSessionLocator`'s known cwd-encoding schemes
    /// (see its doc comment) rather than duplicating that encoding logic
    /// here.
    private static func transcriptCandidates(sessionId: String, cwd: String) -> [URL] {
        let root = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude/projects")
        return ClaudeSessionLocator.projectDirNameCandidates(for: cwd).map { name in
            root.appendingPathComponent(name).appendingPathComponent("\(sessionId).jsonl")
        }
    }

    private static func transcriptURL(sessionId: String, cwd: String) -> URL? {
        transcriptCandidates(sessionId: sessionId, cwd: cwd).first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Tail-read (see `ContextMeter.tailBudgetBytes`) the transcript for
    /// `sessionId`/`cwd` via `FileHandle` seek — never a whole-file read, a
    /// live transcript can run to tens of megabytes. `nil` when the file
    /// doesn't exist (session id not yet flushed to disk, wrong cwd, or a
    /// stale id from a closed/replaced session) or can't be opened.
    private static func readTranscriptTail(sessionId: String, cwd: String,
                                           budget: Int = ContextMeter.tailBudgetBytes) -> Data? {
        guard let url = transcriptURL(sessionId: sessionId, cwd: cwd) else { return nil }
        return readTranscriptTail(url: url, budget: budget)
    }

    private static func readTranscriptTail(url: URL, budget: Int) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url)
        else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        let tailStart = size > UInt64(budget) ? size - UInt64(budget) : 0
        guard (try? handle.seek(toOffset: tailStart)) != nil else { return nil }
        return try? handle.readToEnd()
    }

    /// Timer tick (and the one immediate call from `startContextMeterTimer`)
    /// — resolves the active session, reads+parses off the main queue, then
    /// hops back to apply the result to the bar.
    ///
    /// Fix round 1: bumps `contextMeterGeneration` and captures it BEFORE
    /// dispatching, so a result that comes back after a NEWER refresh has
    /// already started gets dropped instead of clobbering fresher (or
    /// intentionally-blanked) state — a fast tab switch can otherwise have
    /// two background reads in flight at once, and GCD gives no ordering
    /// guarantee between them. Same generation-token pattern as
    /// `SessionSwitcherPanel.scanGeneration` (see its doc comment).
    private func refreshContextMeter() {
        contextMeterGeneration += 1
        let generation = contextMeterGeneration

        guard let sessionId = activeSessionId() else {
            statusBar.contextFraction = nil
            tabStrip.activeContext = nil
            contextTokens = nil
            updateStatusRailTooltip()
            return
        }
        let cwd = OpusPreferences.shared.workingDirectory
        let configuredLimit = OpusPreferences.shared.contextLimitTokens
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let usage = Self.readTranscriptTail(sessionId: sessionId, cwd: cwd)
                .flatMap { ContextMeter.usage(fromTranscriptTail: $0) }
            let result = usage.map { u in
                (tokens: u.tokens, limit: ContextMeter.resolveLimit(
                    modelId: u.modelId,
                    observedTokens: u.tokens,
                    configuredLimit: configuredLimit
                ))
            }
            DispatchQueue.main.async {
                guard let self, self.contextMeterGeneration == generation else { return }
                self.applyContextMeterResult(result)
            }
        }
    }

    /// Main-thread-only: show a background scan's result in the status bar.
    /// `nil` (no transcript, no usage-bearing record yet, or an unreadable
    /// session) shows no context figure rather than a misleading 0 %. The
    /// figure's colour is ChromeStatusView's job.
    private func applyContextMeterResult(_ result: (tokens: Int, limit: Int)?) {
        guard let result, result.limit > 0 else {
            statusBar.contextFraction = nil
            tabStrip.activeContext = nil
            contextTokens = nil
            updateStatusRailTooltip()
            return
        }
        let rawFraction = Double(result.tokens) / Double(result.limit)
        let clampedFraction = CGFloat(min(max(rawFraction, 0), 1))
        statusBar.contextFraction = clampedFraction
        tabStrip.activeContext = clampedFraction
        contextTokens = (result.tokens, result.limit)
        updateStatusRailTooltip()
    }

    /// Word describing `activity` for the tooltip's middle line; nil for
    /// `.idle`, matching `OpusTheme.activityColor`: no dot, no line.
    private func activityTooltipLine(_ activity: PaneActivity) -> String? {
        switch activity {
        case .idle: return nil
        case .working: return "Claude is working"
        case .needsInput: return "Claude needs input"
        case .done: return "Claude finished"
        }
    }

    /// The status bar's tooltip: the token count, what Claude is doing, then
    /// each usage window with its reset moment. Recomposed from both paths
    /// that can change a part, the context refresh and the activity refresh,
    /// so hovering always shows the latest of each.
    private func updateStatusRailTooltip() {
        if activePane?.isCodex == true {
            statusBar.tooltipText = nil
            return
        }
        let core = ChromeStatus.tooltip(tokens: contextTokens?.tokens, limit: contextTokens?.limit, windows: [])
        let usage = ChromeStatus.tooltip(tokens: nil, limit: nil, windows: usageWindows)
        let lines = [core, activityTooltipLine(activeActivity) ?? "", usage].filter { !$0.isEmpty }
        statusBar.tooltipText = lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    // MARK: Cockpit — reply drawer (Cmd+Shift+C)

    /// Places the bars for `layout`, replacing the previous arrangement.
    /// The terminal changes height once, which Claude Code redraws for.
    private func applyChromeLayout(_ layout: ChromeLayout) {
        NSLayoutConstraint.deactivate(chromeConstraints)
        chromeLayout = layout
        chromeConstraints = ChromeArrangement.arrange(
            ChromeViews(top: topBar, bottom: bottomBar, tabs: tabStrip, buttons: buttonBar,
                        status: statusBar, terminal: terminalArea, shelf: shelf),
            in: self, layout: layout)
    }


    /// The toolbar's "⋯" menu: the host's own entries first (pin, open in
    /// Terminal), then bypass permissions and the permission mode, which
    /// only mean something for the shared session. Built on each click, so
    /// every check mark is current.
    private static let restartsTheSession = "Relance Claude dans la même conversation."

    private func makeMoreMenu() -> NSMenu {
        let menu = NSMenu()
        for item in host?.chromeMenuItems() ?? [] { menu.addItem(item) }
        guard useSharedTab0, activePane?.isCodex != true else { return menu }
        if !menu.items.isEmpty { menu.addItem(.separator()) }

        let bypass = NSMenuItem(title: "Passer les permissions (bypass)",
                                action: #selector(bypassToggled), keyEquivalent: "")
        bypass.target = self
        bypass.state = ClaudeBackend.shared.skipPermissionsActive ? .on : .off
        bypass.toolTip = Self.restartsTheSession
        menu.addItem(bypass)

        let modes = NSMenu()
        let current = OpusPreferences.shared.permissionMode
        for mode in OpusPermissionMode.allCases {
            let item = NSMenuItem(title: mode.displayName, action: #selector(permissionModePicked(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            item.state = mode == current ? .on : .off
            item.toolTip = Self.restartsTheSession
            modes.addItem(item)
        }
        let modeItem = NSMenuItem(title: "Mode de permission", action: nil, keyEquivalent: "")
        modeItem.submenu = modes
        menu.addItem(modeItem)
        return menu
    }

    func toggleReplyDrawer() {
        drawerDock?.toggle(.reply)
    }

    private func startReplyDrawerTimer() {
        guard replyDrawerTimer == nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            self?.refreshReplyDrawer()
        }
        timer.tolerance = 1
        replyDrawerTimer = timer
    }

    private func stopReplyDrawerTimer() {
        replyDrawerTimer?.invalidate()
        replyDrawerTimer = nil
    }

    private struct DrawerSource {
        let sessionId: String
        let transcriptURL: URL?
        let cwd: String
        let isCodex: Bool
    }

    private func drawerSource(for pane: TabPane) -> DrawerSource? {
        let cwd = pane.launchDirectory
        if pane.isCodex, let wrapper = pane.wrapper {
            return DrawerSource(sessionId: wrapper.sessionId, transcriptURL: wrapper.codexMonitor?.file,
                                cwd: cwd, isCodex: true)
        }
        guard let id = sessionId(for: pane) else { return nil }
        // A hook can report a different directory after a project switch.
        let reported = ClaudeStateStore.shared.transcriptPath(forPaneToken: ObjectIdentifier(pane.terminal))
        let file = reported.map(URL.init(fileURLWithPath:)) ?? Self.transcriptURL(sessionId: id, cwd: cwd)
        return DrawerSource(sessionId: id, transcriptURL: file, cwd: cwd, isCodex: false)
    }

    func codexRolloutChanged(_ monitor: CodexBridge) {
        if monitor.activity == .working {
            tabPanes.joined().first { $0.wrapper?.codexMonitor === monitor }?.insertedInTerminal = false
        }
        if monitor.rollout.completion != nil, OpusPreferences.shared.autoShowMediaReplies,
           let pane = tabPanes.joined().first(where: { $0.wrapper?.codexMonitor === monitor }),
           let wrapper = pane.wrapper {
            pane.mediaReplies.observe(monitor.rollout, session: wrapper.sessionId, directory: pane.launchDirectory)
            offerMediaReply(in: pane)
        }
        guard tabPanes.indices.contains(activeTabIndex),
              tabPanes[activeTabIndex].contains(where: { $0.wrapper?.codexMonitor === monitor }) else { return }
        if activePane?.wrapper?.codexMonitor === monitor { refreshReplyDrawer() }
        refreshArtifacts()
    }

    private var openingPreparedReply = false

    private var dockFree: Bool {
        guard let drawerDock else { return false }
        return drawerDock.occupant == .none && swipeTarget == nil
    }

    private func offerMediaReply(in pane: TabPane) {
        if readingPane === pane { pane.mediaReplies.dismiss(); return }
        guard let request = pane.mediaReplies.begin(enabled: OpusPreferences.shared.autoShowMediaReplies,
                                                   active: pane === activePane, dockFree: dockFree) else { return }
        let reported = request.text == nil
            ? ClaudeStateStore.shared.transcriptPath(forPaneToken: ObjectIdentifier(pane.terminal)) : nil
        DispatchQueue.global(qos: .utility).async { [weak self, weak pane] in
            let presentation = request.presentation {
                let path = request.transcriptPath.flatMap { $0.isEmpty ? nil : $0 } ?? reported
                let url = path.map(URL.init(fileURLWithPath:))
                    ?? Self.transcriptURL(sessionId: request.session, cwd: request.cwd)
                return url.flatMap { Self.readTranscriptTail(url: $0, budget: ReplyReader.tailBudgetBytes) }
            }
            DispatchQueue.main.async {
                guard let self, let pane else { return }
                let session = pane.isCodex ? pane.wrapper?.sessionId : self.sessionId(for: pane)
                guard pane.mediaReplies.finish(request, active: self.activePane === pane,
                                               dockFree: self.dockFree, hasMedia: presentation != nil,
                                               session: session, enabled: OpusPreferences.shared.autoShowMediaReplies),
                      let presentation else { return }
                self.replyDrawerGeneration += 1
                self.replySession = session
                self.replyCursor = pane.wrapper?.codexMonitor?.rollout ?? CodexRollout()
                self.replyDrawer.isCodex = pane.isCodex
                self.replyDrawer.show(presentation, newTurn: true)
                self.openingPreparedReply = true
                self.drawerDock?.show(.reply)
                self.openingPreparedReply = false
            }
        }
    }

    // The bridge skips history on resume, but the drawer needs the last answer from that history.
    private var replyCursor = CodexRollout()
    private var replySession: String?
    private var replyPending = false

    private func refreshReplyDrawer() {
        guard reader == nil, drawerDock?.occupant == .reply || swipeTarget == .reply else { return }
        let source = activePane.flatMap(drawerSource)
        replyDrawer.isCodex = source?.isCodex == true
        if source?.sessionId != replySession {
            replySession = source?.sessionId
            replyDrawerGeneration += 1
            replyCursor = CodexRollout()
            replyDrawer.reply = nil
        }
        guard let source, let url = source.transcriptURL else { return }
        guard !replyDrawerRefreshInFlight else { replyPending = true; return }
        let generation = replyDrawerGeneration
        let cursor = replyCursor
        let previous = replyDrawer.presentation
        replyDrawerRefreshInFlight = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var next = cursor
            var directory = source.cwd
            let answer: String?
            if source.isCodex {
                try? next.read(url)
                answer = next.latestReply
                directory = next.replyDirectory ?? directory
            } else {
                answer = ReplyReader.lastReply(directory: { directory = $0 }) { budget in
                    Self.readTranscriptTail(url: url, budget: budget)
                }
            }
            let update = previous.text == answer && previous.cwd == directory
                ? nil : ReplyPresentation(text: answer, cwd: directory)
            let result = next
            DispatchQueue.main.async {
                guard let self else { return }
                self.replyDrawerRefreshInFlight = false
                if self.replyDrawerGeneration == generation {
                    self.replyCursor = result
                    if let update { self.replyDrawer.show(update) }
                }
                if self.replyPending {
                    self.replyPending = false
                    self.refreshReplyDrawer()
                }
            }
        }
    }

    private var codexExtractors: [String: CodexArtifactExtractor] = [:]
    private var artifactsPending = false

    /// Clear the drawer AND forget which session it was showing.
    ///
    /// Final-review Important 1: the two early-return branches below used to
    /// clear only the visible list, keeping the bound session ids and their
    /// read offsets. That silently truncated the drawer for the rest of
    /// the process: open on session A at byte offset N, switch to a tab whose
    /// pane has no bound session (one tick empties the list), switch back —
    /// `A == A`, so no reset fires, and the reader resumes at byte N against
    /// an empty list. Everything session A produced before that moment is
    /// gone from the drawer with no visible symptom, which is acceptance
    /// criterion 1 failing quietly. Dropping the id is what guarantees the
    /// next successful refresh takes the reset path and re-reads from 0.
    ///
    /// The generation bump drops a read that is still in flight for the
    /// session being forgotten, so its result cannot repopulate the list we
    /// just decided has no session behind it.
    private func resetArtifactsSession() {
        artifactsSessionIds = []
        artifactsOffsets = [:]
        codexExtractors = [:]
        artifactsGeneration += 1
        artifactsDrawer.update(artifacts: [], hasSession: false, hasTranscript: false)
    }

    private func refreshArtifacts() {
        guard drawerDock?.occupant == .artifacts || swipeTarget == .artifacts else { return }

        // Session resolution and the identity reset run BEFORE the in-flight
        // guard, not after it. A first read of a large transcript takes about
        // 0.8s in release, and a tab switch is most likely during exactly
        // that window; with the guard on top, a refresh arriving mid-read
        // returned without clearing or resetting anything, so switchTab's
        // call below would have been a no-op precisely when it matters most.
        // Every pane of the ACTIVE TAB, not just the focused one. A tab split
        // with Cmd+D is one piece of work seen from two angles, so its panes
        // share one drawer; separate tabs stay separate. That grouping replaced
        // the original one-pane-one-drawer rule.
        artifactsDrawer.isCodex = activePane?.isCodex == true
        let sources = activeTabArtifactSources()
        guard !sources.isEmpty else {
            resetArtifactsSession()
            return
        }

        let ids = Set(sources.map(\.sessionId))
        if ids != artifactsSessionIds {
            artifactsSessionIds = ids
            artifactsOffsets = [:]
            codexExtractors = [:]
            artifactsDrawer.update(artifacts: [], hasSession: true, hasTranscript: false)
            // Any read still in flight belongs to the PREVIOUS tab. Bump here
            // so its result is dropped rather than merged into a list that is
            // now about a different set of sessions.
            artifactsGeneration += 1
        }

        // A session with no transcript on disk yet is not a session with no
        // artifacts, and the drawer says which. With several panes, "has a
        // transcript" is true as soon as ANY of them does.
        let readable = sources.filter { $0.transcriptURL != nil }
        guard !readable.isEmpty else {
            artifactsDrawer.update(artifacts: [], hasSession: true, hasTranscript: false)
            return
        }

        guard !artifactsRefreshInFlight else { artifactsPending = true; return }
        let extractors = codexExtractors

        artifactsGeneration += 1
        let generation = artifactsGeneration
        let offsets = artifactsOffsets
        let existing = artifactsDrawer.artifacts
        artifactsRefreshInFlight = true

        DispatchQueue.global(qos: .utility).async { [weak self] in
            // Read each session from its own offset, then let the store merge
            // them on the shared clock. Ordering by position in a transcript
            // could not have interleaved two sessions; the timestamps can.
            var merged = existing
            var newOffsets = offsets
            var updated = extractors
            for source in readable {
                guard let url = source.transcriptURL else { continue }
                let sessionId = source.sessionId
                var parser = updated[sessionId] ?? CodexArtifactExtractor(cwd: source.cwd)
                let result = TranscriptArtifactReader.read(
                    url: url, from: offsets[sessionId] ?? 0, existing: merged,
                    extract: { line in
                        source.isCodex ? parser.candidates(fromLine: line)
                            : TranscriptArtifactExtractor.candidates(fromLine: line)
                    })
                if source.isCodex { updated[sessionId] = parser }
                merged = result.artifacts
                newOffsets[sessionId] = result.offset
            }
            let parsers = updated
            DispatchQueue.main.async {
                guard let self else { return }
                self.artifactsRefreshInFlight = false
                defer {
                    if self.artifactsPending {
                        self.artifactsPending = false
                        self.refreshArtifacts()
                    }
                }
                guard self.artifactsGeneration == generation else { return }
                self.codexExtractors = parsers
                self.artifactsOffsets = newOffsets
                self.artifactsDrawer.update(
                    artifacts: merged, hasSession: true, hasTranscript: true)
            }
        }
    }

    private func activeTabArtifactSources() -> [DrawerSource] {
        guard tabPanes.indices.contains(activeTabIndex) else { return [] }
        var seen = Set<String>()
        return tabPanes[activeTabIndex].compactMap(drawerSource).filter { seen.insert($0.sessionId).inserted }
    }

    func toggleArtifactsDrawer() {
        drawerDock?.toggle(.artifacts)
    }

    // MARK: Artifacts drawer key routing (Task 10)

    /// Whether the artifacts drawer is the dock's current occupant. Gates
    /// every one of the three forwarding methods below so their key
    /// monitors only fire while the drawer is actually open.
    var artifactsDrawerIsOpen: Bool { drawerDock?.occupant == .artifacts }
    /// Whether the drawer, rather than the terminal, currently owns the
    /// keyboard. Gates the hosts' Escape branch specifically: an open drawer
    /// must not swallow the terminal's Escape (see `ArtifactsDrawerView`'s
    /// `hasFocus` doc comment).
    var artifactsDrawerHasFocus: Bool { artifactsDrawer.hasFocus }
    func focusArtifactsFilter() { artifactsDrawer.focusFilter() }
    func handleArtifactsEscape() -> Bool { artifactsDrawer.handleEscape() }
    func handleArtifactsSpace() -> Bool { artifactsDrawer.handleSpace() }
    func handleArtifactsReturn() -> Bool { artifactsDrawer.handleReturn() }
    /// Left/right step the chips while the drawer's table has focus. Up/down
    /// are NOT routed: NSTableView already walks its own rows, and taking
    /// them here would only reimplement that badly.
    func handleArtifactsHorizontalArrow(_ direction: Int) -> Bool {
        artifactsDrawer.handleHorizontalArrow(direction: direction)
    }

    // MARK: Artifacts drawer toggle button

    // MARK: Dangerous-mode shield button

    @objc private func bypassToggled() {
        ClaudeBackend.shared.toggleSkipPermissions()
    }

    @objc private func permissionModePicked(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = OpusPermissionMode(rawValue: raw),
              mode != OpusPreferences.shared.permissionMode else { return }   // re-picking the checked mode must not kill a running turn
        OpusPreferences.shared.permissionMode = mode
        ClaudeBackend.shared.restart(resume: true)   // same conversation, new flags
    }

    // MARK: Cockpit — Cmd+click file[:line] → editor (Lot 3, Task 5)

    /// Hit-test every visible pane in the ACTIVE tab (splits put more than
    /// one on screen at once; other tabs are hidden and out of scope) for
    /// the one containing `windowPoint`, read the terminal rows around the
    /// click, try to resolve a file reference, and open it if the file
    /// actually exists, or else a web address written without its scheme.
    /// Returns `true` only when something was opened —
    /// that's what tells the installing monitor whether to swallow the
    /// click (suppress selection) or let it fall through to SwiftTerm.
    private func handleCommandClick(at windowPoint: NSPoint) -> Bool {
        guard tabPanes.indices.contains(activeTabIndex) else { return false }
        for pane in tabPanes[activeTabIndex] {
            let terminal = pane.terminal
            guard !terminal.isHidden else { continue }
            let local = terminal.convert(windowPoint, from: nil)
            guard terminal.bounds.contains(local), reaches(terminal, at: windowPoint) else { continue }

            guard let hit = Self.resolvePathClick(in: terminal, at: local) else { return false }
            let cwd = pane.launchDirectory
            let fm = FileManager.default
            guard let found = PathDetector.resolve(rows: hit.rows, clickRow: hit.row, clickColumn: hit.col,
                                                   cwd: cwd, exists: { fm.fileExists(atPath: $0) })
            else {
                // Nothing on disk: a web address without its scheme, which
                // SwiftTerm would block as a missing relative path.
                guard let url = WebAddress.at(line: hit.rows[hit.row], clickColumn: hit.col) else { return false }
                NSWorkspace.shared.open(url)
                return true
            }
            var isDirectory: ObjCBool = false
            _ = fm.fileExists(atPath: found.path, isDirectory: &isDirectory)
            open(Self.clickTarget(path: found.path, line: found.line, isDirectory: isDirectory.boolValue,
                                  isText: !isDirectory.boolValue && TextSniffer.isTextFile(atPath: found.path)))
            return true
        }
        return false
    }

    /// Maps a click already known to be inside `terminal`'s bounds to the
    /// rows around it, the clicked one's index among them and the column.
    /// Two rows either side cover a path Claude Code wrapped onto a second or
    /// third row. Returns `nil` when the column falls outside the terminal's
    /// actual `cols`/`rows` grid: the click missed the glyph area entirely
    /// (e.g. landed on the scroller strip) and there's no line to read.
    static func resolvePathClick(in terminal: TerminalView, at local: NSPoint) -> (rows: [String], row: Int, col: Int)? {
        guard let cell = Self.cell(in: terminal, at: local) else { return nil }
        let around = max(0, cell.row - 2)..<min(terminal.terminalDimensions.rows, cell.row + 3)
        let rows = terminal.visibleRowsText(around)
        guard rows.count == around.count else { return nil }
        return (rows, cell.row - around.lowerBound, cell.col)
    }

    /// The (column, on-screen row) of the cell under a point already known
    /// to be inside `terminal`. The arithmetic and its two traps (the
    /// cell size, the unflipped view) are explained inline.
    static func cell(in terminal: TerminalView, at local: NSPoint) -> (col: Int, row: Int)? {
        let size = terminal.terminalDimensions
        let cols = size.cols
        let rows = size.rows
        guard cols > 0, rows > 0 else { return nil }

        // The cell size is the font's, not the view's size over the grid:
        // SwiftTerm fits as many whole cells as it can and leaves the rest
        // as a strip at the bottom and at the right. Dividing the view by
        // the grid spreads that strip over every cell, and the error adds up
        // to a whole row by the bottom rows, where Claude Code draws its
        // input. `getOptimalFrameSize` is the grid at the real cell size
        // plus the scroller strip SwiftTerm reserves, which it does only for
        // a `.legacy` scroller (an `.overlay` one floats over the text).
        let optimal = terminal.getOptimalFrameSize()
        let scrollerWidth = terminal.scrollerStyle == .legacy
            ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
        let cellWidth = (optimal.width - scrollerWidth) / CGFloat(cols)
        let cellHeight = optimal.height / CGFloat(rows)
        guard cellWidth > 0, cellHeight > 0 else { return nil }

        let col = Int(floor(local.x / cellWidth))
        // TerminalView is never flipped (no `isFlipped` override anywhere
        // in SwiftTerm's Apple/Mac backend — confirmed by reading
        // Apple/AppleTerminalView.swift and Mac/MacTerminalView.swift), so
        // it uses AppKit's default: bounds.y = 0 is the BOTTOM of the view,
        // y grows upward. Row 0 on screen is the TOP, so distance from the
        // top — what row math wants — is `bounds.height - local.y`.
        let rowOnScreen = Int(floor((terminal.bounds.height - local.y) / cellHeight))
        guard col >= 0, col < cols, rowOnScreen >= 0, rowOnScreen < rows else { return nil }

        // `Terminal.getLine(row:)` takes a VIEWPORT-relative row, not an
        // absolute scrollback index, despite its doc comment's misleading
        // "relative to the scroll buffer" wording: the implementation is
        // `buffer.lines[row + buffer.yDisp]` guarded by `row >= rows` (the
        // small on-screen row count, ~25-50, not the scrollback depth) —
        // confirmed against SwiftTerm's own HeadlessUsage.md example,
        // which loops `for row in 0..<terminal.rows { terminal.getLine(row:
        // row) }`. So `rowOnScreen` (0 = top visible row, same convention
        // this function already computed) is exactly the right argument.
        // Adding `getTopVisibleRow()` first — what the brief suggested —
        // would double-count `yDisp` and blow that `row >= rows` guard for
        // any pane with scrollback beyond one screen, returning nil on
        // almost every real click. getTopVisibleRow() is therefore
        // deliberately NOT used here.
        return (col, rowOnScreen)
    }

    /// A scroll event's phases as a swipe phase: momentum first, then the
    /// gesture's own; nil for a wheel (no phase) or a gesture that has not
    /// begun moving (`.mayBegin`).
    static func swipePhase(phase: NSEvent.Phase, momentumPhase: NSEvent.Phase) -> DrawerSwipeTracker.Phase? {
        if !momentumPhase.isEmpty { return .momentum }
        if phase.contains(.began) { return .began }
        if phase.contains(.changed) { return .changed }
        if phase.contains(.ended) { return .ended }
        if phase.contains(.cancelled) { return .cancelled }
        return nil
    }

    /// One scroll event of a possible drawer swipe; true when it was the
    /// swipe's and must not reach the terminal. A gesture counts only if it
    /// starts over the terminal area, drawers included.
    private func handleSwipe(_ event: NSEvent) -> Bool {
        guard let dock = drawerDock else { return false }
        guard let phase = Self.swipePhase(phase: event.phase, momentumPhase: event.momentumPhase) else { return false }
        if phase == .began, let lost = swipeTarget {
            // The previous swipe never reported its end: put its drawer back
            // where it was before starting over.
            swipeTarget = nil
            dock.endInteractive(open: dock.occupant == lost)
        }
        if phase == .began, !terminalArea.bounds.contains(terminalArea.convert(event.locationInWindow, from: nil)) {
            // Forget the previous gesture, so its momentum rule cannot leak
            // into this one.
            swipeTracker = DrawerSwipeTracker()
            return false
        }

        let output = swipeTracker.feed(
            phase: phase,
            fingerDX: DrawerSwipeTracker.fingerDX(scrollingDeltaX: event.scrollingDeltaX,
                                                  invertedFromDevice: event.isDirectionInvertedFromDevice),
            dy: event.scrollingDeltaY, time: event.timestamp,
            open: dock.occupant, width: { dock.currentWidth(for: $0) })
        switch output {
        case .passThrough:
            return false
        case .consume:
            return true
        case .progress(let target, let progress):
            if swipeTarget != target {
                swipeTarget = target
                dock.beginInteractive(target)
                if target == .reply { refreshReplyDrawer() } else { refreshArtifacts() }
            }
            dock.setInteractiveProgress(progress)
            return true
        case .finish(_, let open):
            swipeTarget = nil
            dock.endInteractive(open: open)
            return true
        }
    }

    /// Whether a click at `windowPoint` reaches `terminal` itself: a drawer
    /// lying over it, a button or an overlay takes the click instead.
    private func reaches(_ terminal: TerminalView, at windowPoint: NSPoint) -> Bool {
        guard let root = window?.contentView else { return false }
        let point = root.superview?.convert(windowPoint, from: nil) ?? windowPoint
        return root.hitTest(point)?.isDescendant(of: terminal) ?? false
    }

    /// A plain click: when it landed in Claude Code's input on the live
    /// screen, send the arrow keys that bring the cursor under it.
    private func handlePromptClick(at windowPoint: NSPoint) {
        guard activePane?.isCodex != true else { return }
        guard tabPanes.indices.contains(activeTabIndex) else { return }
        for pane in tabPanes[activeTabIndex] {
            let terminal = pane.terminal
            guard !terminal.isHidden else { continue }
            let local = terminal.convert(windowPoint, from: nil)
            guard terminal.bounds.contains(local), reaches(terminal, at: windowPoint) else { continue }
            // Scrolled back through history, the rows under the click are
            // not the input any more, whatever they show.
            guard !terminal.canScroll || terminal.scrollPosition >= 1,
                  let click = Self.cell(in: terminal, at: local) else { return }
            let send: (ArraySlice<UInt8>) -> Void
            if let wrapper = pane.wrapper {
                send = { wrapper.sendInput(bytes: $0) }
            } else {
                send = { ClaudeBackend.shared.send(data: $0) }
            }
            moveCursor(in: terminal, to: click, send: send, allowVertical: true)
            return
        }
    }

    /// One step of the walk. A vertical step is followed, once Claude Code
    /// has redrawn, by a second call that reads where the cursor landed and
    /// sends the horizontal part; that call may not go vertical again, so a
    /// row that cannot be reached ends the walk instead of looping.
    private func moveCursor(in terminal: TerminalView, to click: (col: Int, row: Int),
                            send: @escaping (ArraySlice<UInt8>) -> Void, allowVertical: Bool) {
        guard let screen = terminal.terminalContentSnapshot(region: .viewport),
              let step = PromptClick.keys(in: screen, click: click, allowVertical: allowVertical)
        else { return }
        send(ArraySlice(step.keys))
        if step.isVertical {
            afterCursorReaches(row: click.row, in: terminal, by: Date().addingTimeInterval(0.3)) { [weak self] in
                self?.moveCursor(in: terminal, to: click, send: send, allowVertical: false)
            }
        }
    }

    /// Claude Code moves its cursor within a frame or two of an arrow key, so
    /// the cursor is read every few milliseconds rather than after a fixed
    /// wait. Past `deadline` the next step runs anyway, and ends the walk if
    /// the row was not reached.
    private func afterCursorReaches(row: Int, in terminal: TerminalView, by deadline: Date,
                                    then next: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.008) { [weak self] in
            guard let self, let screen = terminal.terminalContentSnapshot(region: .viewport) else { return }
            if screen.cursorRow - screen.capturedRange.lowerBound == row || Date() >= deadline {
                next()
            } else {
                self.afterCursorReaches(row: row, in: terminal, by: deadline, then: next)
            }
        }
    }

    enum ClickTarget: Equatable {
        case finder(URL)
        case editor(path: String, line: Int?)
        case ownApp(URL)
    }

    /// A folder opens in the Finder (an editor would open it as a project),
    /// a text file in the editor at its line, and any other file (a PDF, an
    /// image, a video) in the app the system opens it with.
    static func clickTarget(path: String, line: Int?, isDirectory: Bool, isText: Bool) -> ClickTarget {
        if isDirectory { return .finder(URL(fileURLWithPath: path)) }
        return isText ? .editor(path: path, line: line) : .ownApp(URL(fileURLWithPath: path))
    }

    private func open(_ target: ClickTarget) {
        switch target {
        case .finder(let url), .ownApp(let url): NSWorkspace.shared.open(url)
        case .editor(let path, let line): openInEditor(path: path, line: line)
        }
    }

    /// Run `OpusPreferences.editorCommand` with `{target}` replaced by the
    /// shell-quoted `path` (or `path:line`), off the main queue since
    /// `Process.waitUntilExit()` blocks. Falls back to
    /// `NSWorkspace.shared.open` — which at least opens the file in
    /// whatever app is registered for it — on a non-zero exit or a launch
    /// failure (e.g. the configured command isn't installed).
    private func openInEditor(path: String, line: Int?) {
        let target = line.map { "\(path):\($0)" } ?? path
        let command = OpusPreferences.shared.editorCommand
            .replacingOccurrences(of: "{target}", with: OpusPreferences.shellSingleQuoted(target))
        DispatchQueue.global(qos: .userInitiated).async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = ["-lc", command]
            let openFallback = { DispatchQueue.main.async { NSWorkspace.shared.open(URL(fileURLWithPath: path)) } }
            do {
                try process.run()
                process.waitUntilExit()
                if process.terminationStatus != 0 { openFallback() }
            } catch {
                openFallback()
            }
        }
    }

    // MARK: Find bar (Cmd+F scrollback search over SwiftTerm's built-in engine)

    /// Fix 2 (v1.4.2) — which way a find navigation moves: `.up` = older/
    /// earlier lines (SwiftTerm's findPrevious), `.down` = newer/toward the
    /// bottom (findNext). Same up/down framing as onSearchUp/onSearchDown.
    /// Internal (not `private`), not `public` — v1.4.2 task-review Finding 2:
    /// `resolveMatchDisplay` below takes it as a parameter so tests can
    /// exercise the safety guard via `@testable import Opus`.
    enum FindDirection { case up, down }

    /// Fix 2 (v1.4.2) — our own 1-based "n / total" bookkeeping for the
    /// find-bar match counter. SwiftTerm's find cursor is entirely internal
    /// (SearchService/SearchEngine are not `public`), so there is no way to
    /// read "which match number is this" back out of SwiftTerm itself; this
    /// is purely our own approximation, advanced in lockstep with each
    /// successful navigation via `navigateFind`. It CAN drift from
    /// SwiftTerm's true cursor position if the buffer changes (new output
    /// streaming in) mid-search, since nothing re-validates it against
    /// SwiftTerm's live state — only a fresh navigation (or a term change,
    /// which resets it to 0) ever recomputes it.
    private var matchIndex = 0
    private var matchTotal = 0

    /// v1.4.2 task-review Finding 1 — bumped every time `navigateFind`
    /// kicks off a background harvest+count, and captured by that
    /// dispatch's completion closure. A completion whose captured
    /// generation no longer matches `matchCountGeneration` (a NEWER
    /// navigation started, or the term/bar was cleared in the meantime) is
    /// dropped instead of clobbering fresher state — same pattern as
    /// `contextMeterGeneration` (see `refreshContextMeter`'s doc comment
    /// above) and `SessionSwitcherPanel.scanGeneration`.
    private var matchCountGeneration = 0

    /// v1.4.2 task-review Finding 1 — short-lived cache of a harvest+count
    /// result, keyed by search term. Rapid arrow-key repeats (measured
    /// faster than the ~100ms+ a fresh scan can cost — see
    /// `harvestBufferLines`'s doc comment) hit this instead of
    /// re-harvesting/re-counting on every keystroke: the FIRST navigation
    /// for a term still pays the cost (harvest synchronously, count on a
    /// background queue — see `scheduleMatchCount`), but every repeat
    /// within `ttl` of the SAME term reuses the cached total synchronously,
    /// with no background hop at all.
    ///
    /// Invalidated by (a) a different search term, or (b) more than `ttl`
    /// elapsed — `isValid(for:terminalIdentity:)` checks both, plus a third
    /// structural guard this class needed regardless of the brief's (a)/(b)/
    /// (c) list: the harvested TERMINAL must also match. Without that, tab-
    /// switching (which leaves `lastSearchTerm` etc. alone — see
    /// `navigateFind`) and re-searching the SAME term in a DIFFERENT tab
    /// within `ttl` would apply the old tab's total to the new tab's
    /// buffer, since the jump itself always re-resolves `activeTerminal`
    /// fresh on every call regardless of caching. There is deliberately no
    /// (c) "buffer changed" invalidation: nothing PUBLIC on SwiftTerm's
    /// Terminal/Buffer offers a cheap dirty signal to hang that on.
    /// Checked (reading `.build/checkouts/SwiftTerm`): `BufferLine.isWrapped`
    /// and `Buffer.lines`/`linesTop` are all non-`public` (module-internal);
    /// the one PUBLIC candidate, `Terminal.getScrollInvariantUpdateRange()`,
    /// is continuously drained by `AppleTerminalView`'s own render pass via
    /// `terminal.clearUpdateRange()` (Apple/AppleTerminalView.swift:1572-1584)
    /// — by the time this cache would consult it, it no longer reflects
    /// "changed since I last looked," it reflects "changed since the view
    /// last redrew," which can be milliseconds ago regardless of whether
    /// OUR last harvest was 0.1s or 1.9s back. So this cache relies on
    /// (a)+(b) only, same as the brief authorized as a fallback.
    private struct HarvestCache {
        let term: String
        /// Which TerminalView was harvested — switching tabs (or splitting/
        /// closing panes) changes `activeTerminal` without necessarily
        /// closing the find bar's underlying state (`lastSearchTerm` etc.
        /// intentionally survive a tab switch, same as before this fix).
        /// Without pinning the cache to the terminal it came from, searching
        /// the SAME term again in a DIFFERENT tab within `ttl` would apply
        /// the old tab's total to the new tab's buffer — a real
        /// contradiction, not just staleness, since the jump itself always
        /// re-resolves `activeTerminal` fresh on every call.
        let terminalIdentity: ObjectIdentifier
        /// Stored alongside `total` per the brief, even though the current
        /// cache-hit path (`navigateFind`) only reads `total` back out —
        /// kept for any future feature that wants the actual harvested
        /// lines (e.g. a match-preview) without paying for a re-harvest.
        let lines: [String]
        let total: Int
        let timestamp: Date

        static let ttl: TimeInterval = 2.0

        func isValid(for term: String, terminalIdentity: ObjectIdentifier) -> Bool {
            self.term == term
                && self.terminalIdentity == terminalIdentity
                && Date().timeIntervalSince(timestamp) < Self.ttl
        }
    }
    private var harvestCache: HarvestCache?

    /// Single entry point for every find navigation: the bar's Enter/
    /// Shift+Enter/arrow keys (wired in toggleFindBar below) AND the
    /// Cmd+G/Cmd+Shift+G repeat hotkeys (searchUpInActivePane/
    /// searchDownInActivePane) all route through here, so the "n / total"
    /// counter stays correct no matter which path triggered the search.
    ///
    /// v1.4.2 task-review Finding 1 — the actual jump (`findPrevious`/
    /// `findNext`) is ALWAYS synchronous and immediate: it never waits on
    /// match counting, which is the part that was measured expensive (21ms
    /// harvest + 84ms count at the default 10k scrollback, 535ms at the
    /// old 50k cap — see `harvestBufferLines`'s doc comment). The counter
    /// text is then either updated immediately (cache hit —
    /// `HarvestCache.isValid(for:)`) or replaced with the "unknown position"
    /// placeholder right away, pending a background count landing
    /// (`scheduleMatchCount`) — never left showing a STALE label, and never
    /// shown for a stale term (a fresh term's real position is only shown
    /// once ITS count lands).
    ///
    /// v1.5 re-review of 43853ca (Finding: stale "no match" over a
    /// highlighted result) — the sequence this closes: search term A finds
    /// nothing (`applyMatchDisplay` writes "no match" synchronously, see the
    /// `guard found` branch below), then search term B's jump succeeds
    /// (`found == true`, and SwiftTerm has ALREADY highlighted it on screen)
    /// but is a cache miss, so its count goes async. Before this fix, the
    /// label sat at term A's stale "no match" for the ~84ms the background
    /// count took — directly contradicting the highlight the user could
    /// already see. Fixed in the cache-miss branch below: write the
    /// placeholder BEFORE dispatching, not after.
    private func navigateFind(term: String, direction: FindDirection) {
        guard !term.isEmpty else {
            // Fix 2 (v1.4.2): "empty when the search term is empty." This
            // deliberately does NOT touch `lastSearchTerm` — Cmd+G still
            // repeats whatever was last actually searched even if Enter
            // fires while the field is momentarily empty.
            matchIndex = 0
            matchTotal = 0
            matchCountGeneration += 1   // drop any in-flight count
            findBar?.updateMatchCounter("")
            return
        }
        if term != lastSearchTerm {
            matchIndex = 0   // fresh term — the old index no longer means anything
        }
        lastSearchTerm = term

        let found: Bool
        switch direction {
        case .up:   found = activeTerminal?.findPrevious(term) ?? false
        case .down: found = activeTerminal?.findNext(term) ?? false
        }

        // `terminal` (needed below to key the cache) is resolved fresh here
        // rather than reusing whatever `activeTerminal?.findPrevious`/
        // `findNext` above saw — `found == true` guarantees it was non-nil
        // at that call, and nothing else runs on this single thread in
        // between, so re-reading it is exactly the same value.
        guard found, let terminal = activeTerminal else {
            // SwiftTerm itself found nothing (or there's no active terminal
            // at all) — unambiguous, no need to harvest/count.
            matchCountGeneration += 1   // drop any in-flight count from a previous nav
            applyMatchDisplay(found: false, total: 0, direction: direction)
            return
        }
        let terminalIdentity = ObjectIdentifier(terminal)

        if let cache = harvestCache, cache.isValid(for: term, terminalIdentity: terminalIdentity) {
            applyMatchDisplay(found: true, total: cache.total, direction: direction)
            return
        }
        // v1.5 re-review of 43853ca — SwiftTerm already jumped to (and
        // highlighted) a match by this point, but the real "n / total"
        // count is about to go async below. Paint the placeholder onto the
        // bar RIGHT NOW rather than leaving whatever text was there before
        // this call — including a stale "no match" left over from a PRIOR
        // search term that failed (see this method's own doc comment above
        // for the exact repro) — sitting under a highlight it now
        // contradicts for the ~84ms the background count takes.
        //
        // Goes straight to `findBar?.updateMatchCounter`, NOT through
        // `applyMatchDisplay` — that would also overwrite `matchIndex`/
        // `matchTotal`, and `scheduleMatchCount`'s eventual completion still
        // needs THIS navigation's real `matchIndex` (captured below as
        // `previousIndex`) to compute the correct next position once the
        // count lands. Only the visible label changes here; the index
        // bookkeeping is untouched.
        let placeholder = Self.scheduledCountPlaceholder(previousIndex: matchIndex, direction: direction)
        findBar?.updateMatchCounter(placeholder)
        scheduleMatchCount(term: term, direction: direction, terminalIdentity: terminalIdentity)
    }

    /// v1.4.2 task-review Finding 1 — the actual side-effecting half of a
    /// match-count result: runs `Self.resolveMatchDisplay` (pure, unit-
    /// tested) and applies it to `matchIndex`/`matchTotal`/the bar. Called
    /// either synchronously from `navigateFind` (cache hit / not-found) or
    /// from `scheduleMatchCount`'s background-count completion.
    private func applyMatchDisplay(found: Bool, total: Int, direction: FindDirection) {
        let result = Self.resolveMatchDisplay(found: found, total: total, previousIndex: matchIndex, direction: direction)
        matchIndex = result.index
        matchTotal = result.total
        findBar?.updateMatchCounter(result.text)
    }

    /// v1.4.2 task-review Finding 2 — pure computation of the find-bar's
    /// next display text + matchIndex, given a jump's `found` result, the
    /// (possibly cached, possibly async-arrived) `total`, the PREVIOUS
    /// matchIndex, and which way the jump moved. Extracted as a pure static
    /// func so the SAFETY GUARD below is unit-testable without a live
    /// TerminalView/SwiftTerm buffer.
    ///
    /// v1.5.1 — INDEX MEANING: `nextIndex` is the
    /// match's POSITION IN THE CONVERSATION, 1 = oldest/topmost match,
    /// `total` = newest/bottom-most. It is still our own approximation, not
    /// SwiftTerm's real search cursor — SwiftTerm's cursor is entirely
    /// internal (SearchService/SearchEngine are not `public`), so there is
    /// no way to read "which match, positionally" back out of SwiftTerm
    /// itself; this is advanced in lockstep with each successful navigation
    /// via `navigateFind`, same as before. It is ALSO built on the
    /// assumption that the FIRST navigation of a fresh search starts from
    /// the bottom of the buffer (the terminal's normal resting position —
    /// see FindBarView's Fix 5b doc comment): a fresh `.up` (searching
    /// backward from the bottom) is defined to land on `total`, the newest
    /// match, and a fresh `.down` on `1`, the oldest. If the user had
    /// scrolled up before opening the find bar, SwiftTerm's actual first
    /// jump may not match that assumption and the displayed number can be
    /// off — the same honest caveat as before this fix, now restated for
    /// the new meaning.
    ///
    /// Before this fix the index counted ORDER OF VISIT instead (`.up`
    /// incremented 1, 2, 3… as the user walked backward through history,
    /// wrapping to 1 at the top; `.down` decremented, wrapping to `total`
    /// at the bottom) — a number that told the user how many jumps they'd
    /// made, never WHERE they were, and that moved in a DIFFERENT direction
    /// each time the search wrapped. On screen that read as a counter
    /// starting at the newest message, counting down, then jumping back to
    /// the top, which is the bug this replaced.
    ///
    /// SAFETY GUARD: SwiftTerm's own search
    /// (`SearchService.findAll`/`SearchLineCache.translateBufferLineToStringWithWrap`)
    /// stitches soft-wrapped rows into one logical line before matching.
    /// Our own harvest (`harvestBufferLines`) reads each row independently
    /// — verified `BufferLine.isWrapped` is NOT `public` in the vendored
    /// SwiftTerm (`.build/checkouts/SwiftTerm/Sources/SwiftTerm/BufferLine.swift:24`,
    /// declared `var isWrapped: Bool` with no access modifier, i.e.
    /// module-internal), so there is no way to reproduce that stitching
    /// from outside the module. Worst case: a match straddling a wrap is
    /// findable/highlighted by SwiftTerm (`found == true`) but invisible to
    /// our own count (`total == 0`). Showing "no match" in that case would
    /// directly contradict what the user can see highlighted on screen — so
    /// this shows the position as unknown ("…") instead of lying about it.
    static func resolveMatchDisplay(found: Bool, total: Int, previousIndex: Int, direction: FindDirection) -> (text: String, index: Int, total: Int) {
        guard found else {
            return ("no match", 0, 0)
        }
        guard total > 0 else {
            return ("…", 0, 0)
        }
        let nextIndex: Int
        switch direction {
        // .up walks toward OLDER matches — position decreases, wrapping
        // from 1 (oldest) back to `total` (newest). A fresh search
        // (previousIndex == 0) satisfies `<= 1` and lands on `total`, the
        // newest match — what a backward search from the bottom finds first.
        case .up:   nextIndex = previousIndex <= 1 ? total : previousIndex - 1
        // .down walks toward NEWER matches — position increases, wrapping
        // from `total` (newest) back to 1 (oldest). A fresh search
        // (previousIndex == 0) never satisfies `>= total` (total >= 1) and
        // lands on 1, the oldest match — what a forward search from the
        // bottom wraps immediately to.
        case .down: nextIndex = previousIndex >= total ? 1 : previousIndex + 1
        }
        return ("\(nextIndex) / \(total)", nextIndex, total)
    }

    /// v1.5 re-review of 43853ca — the exact text `navigateFind` paints onto
    /// the counter the instant a jump succeeds (`found == true`) but its
    /// count is a cache miss and about to go async (`scheduleMatchCount`).
    /// Pure + static, wrapping `resolveMatchDisplay(found: true, total: 0,
    /// ...)` — the SAME found-but-total-unknown case Finding 2 above
    /// established — rather than a second "…" literal, so the two can never
    /// silently drift apart. `previousIndex`/`direction` are accepted (and
    /// forwarded) purely so this stays a faithful call to
    /// `resolveMatchDisplay`; the `guard total > 0` branch it hits ignores
    /// both and always returns "…" regardless.
    static func scheduledCountPlaceholder(previousIndex: Int, direction: FindDirection) -> String {
        resolveMatchDisplay(found: true, total: 0, previousIndex: previousIndex, direction: direction).text
    }

    /// v1.4.2 task-review Finding 1 — harvest (synchronously, on main — see
    /// `harvestBufferLines`'s doc comment for why) then count (on a
    /// background queue) for a cache-miss navigation. `generation` guards
    /// the eventual `DispatchQueue.main.async` apply against a newer
    /// navigation (or a term/bar clear) having started in the meantime —
    /// same discard-stale-result shape as `refreshContextMeter`.
    private func scheduleMatchCount(term: String, direction: FindDirection, terminalIdentity: ObjectIdentifier) {
        matchCountGeneration += 1
        let generation = matchCountGeneration
        let lines = harvestBufferLines()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let total = MatchCounter.count(term: term, in: lines)
            DispatchQueue.main.async {
                guard let self, self.matchCountGeneration == generation else { return }
                self.harvestCache = HarvestCache(term: term, terminalIdentity: terminalIdentity, lines: lines, total: total, timestamp: Date())
                self.applyMatchDisplay(found: true, total: total, direction: direction)
            }
        }
    }

    /// v1.4.2 task-review Finding 3 — pure derivation of the harvest cap
    /// from the user's configured scrollback (`OpusPreferences.scrollbackLines`,
    /// up to 200_000) instead of the old hardcoded 50_000, which silently
    /// undercounted matches beyond row 50k while SwiftTerm could still
    /// navigate to them. `+1_000` headroom covers the terminal's own
    /// on-screen rows sitting atop the scrollback proper; the 200_000
    /// ceiling bounds worst-case work regardless of the preference value
    /// (matches `OpusPreferences.scrollbackLines`'s own clamp ceiling, so
    /// this can never exceed what the buffer itself retains anyway). Pure +
    /// static so it's unit-testable without a live terminal/preferences
    /// singleton.
    static func harvestCap(scrollbackLines: Int) -> Int {
        min(200_000, scrollbackLines + 1_000)
    }

    /// Fix 2 (v1.4.2) — harvest the ACTIVE terminal's buffer as plain-text
    /// lines, feeding `MatchCounter`. SwiftTerm's own match counting
    /// (`SearchService.findAll`) is `internal` — not usable from here — so
    /// this copies the same rows through `terminalContentSnapshot`, capped
    /// via `harvestCap(scrollbackLines:)` (was a hardcoded 50_000) so the cap
    /// tracks the user's actual configured scrollback instead of silently
    /// under-counting past it. The snapshot is copied under SwiftTerm's own
    /// terminal lock, so the rows are safe to read whatever thread parses;
    /// `MatchCounter.count()` over the copied `[String]` is what moves to
    /// background (`scheduleMatchCount`), which is also where the
    /// worse-scaling cost lives.
    private func harvestBufferLines() -> [String] {
        let cap = Self.harvestCap(scrollbackLines: OpusPreferences.shared.scrollbackLines)
        guard let snapshot = activeTerminal?.terminalContentSnapshot(region: .history(maximumScrollbackRows: cap))
        else { return [] }
        return snapshot.rows.map(\.text)
    }

    /// The Cmd+F bar: at the top of the terminal area, under the toolbar
    /// (or under the panel's padding with one bottom bar), never over the
    /// tabs.
    static func findBarConstraints(_ bar: NSView, terminalArea area: NSView) -> [NSLayoutConstraint] {
        [
            bar.topAnchor.constraint(equalTo: area.topAnchor, constant: 2),
            bar.leadingAnchor.constraint(equalTo: area.leadingAnchor, constant: 60),
            bar.widthAnchor.constraint(equalToConstant: 320),
            bar.heightAnchor.constraint(equalToConstant: 30),
        ]
    }
    func toggleFindBar() {
        if let bar = findBar {
            bar.removeFromSuperview()
            findBar = nil
            activeTerminal?.clearSearch()
            if let t = activeTerminal { window?.makeFirstResponder(t) }
            return
        }
        let bar = FindBarView(frame: .zero)
        bar.translatesAutoresizingMaskIntoConstraints = false
        // Fix 5b (v1.4.1): Enter (onSearchUp) → SwiftTerm's findPrevious
        // (backward through the buffer, toward older/earlier lines — "up").
        // Shift+Enter (onSearchDown) → findNext (toward the bottom). Fix 2
        // (v1.4.2): arrow keys land on these same two callbacks (see
        // FindBarView.control(_:textView:doCommandBy:)); both now route
        // through navigateFind so the match counter tracks every path.
        bar.onSearchUp = { [weak self] term in self?.navigateFind(term: term, direction: .up) }
        bar.onSearchDown = { [weak self] term in self?.navigateFind(term: term, direction: .down) }
        bar.onClose = { [weak self] in self?.toggleFindBar() }
        addSubview(bar)
        NSLayoutConstraint.activate(Self.findBarConstraints(bar, terminalArea: terminalArea))
        window?.makeFirstResponder(bar.field)
        findBar = bar
    }

    /// Repeat the last find-bar search UPWARD (older/earlier lines) —
    /// Cmd+G. Fix 5b (v1.4.1) rename from findNextInActivePane: the method
    /// now calls SwiftTerm's findPrevious, so the old "next" name would
    /// have been actively misleading about which direction it searches.
    /// Fix 2 (v1.4.2): routes through navigateFind so Cmd+G keeps the match
    /// counter current too, not just the bar's own Enter/arrows.
    func searchUpInActivePane()   { if !lastSearchTerm.isEmpty { navigateFind(term: lastSearchTerm, direction: .up) } }
    /// Repeat the last find-bar search DOWNWARD (toward the bottom) —
    /// Cmd+Shift+G. Renamed from findPreviousInActivePane for the same
    /// reason as searchUpInActivePane above. Fix 2 (v1.4.2): same
    /// navigateFind routing as searchUpInActivePane.
    func searchDownInActivePane() { if !lastSearchTerm.isEmpty { navigateFind(term: lastSearchTerm, direction: .down) } }

    /// Claude Code renders its prompt line with the "❯" glyph — jumping
    /// between prompts is a search in disguise (SwiftTerm's public findNext/
    /// findPrevious scroll to the result; scrollTo(row:) is internal, so the
    /// search engine is the only public scrolling road).
    func jumpToPreviousPrompt() { if activePane?.isCodex != true { _ = activeTerminal?.findPrevious("❯ ") } }
    func jumpToNextPrompt() { if activePane?.isCodex != true { _ = activeTerminal?.findNext("❯ ") } }

    /// True while the find bar's field (or its field editor) owns focus.
    /// The key monitors must not act on the live panes in that state.
    ///
    /// Verified empirically (small AppKit harness outside the test target,
    /// since XCTest can't reliably drive real firstResponder/field-editor
    /// state): starting an edit on an NSSearchField makes the window's
    /// firstResponder the shared field-editor NSTextView, and that view IS
    /// nested inside the search field's view hierarchy for the duration of
    /// editing (AppKit inserts it as a subview to render the caret/selection).
    /// So `isDescendant(of: bar)` alone catches both "the field itself has
    /// focus" and "the field editor is actively editing it" — no fallback
    /// to `bar.field.currentEditor()` needed, though that also held true
    /// in the same harness.
    var findBarHasFocus: Bool {
        guard let bar = findBar, let fr = window?.firstResponder as? NSView else { return false }
        return fr.isDescendant(of: bar)
    }

    /// The find bar targets the active pane; when that context changes the
    /// bar must go with it, or blind keystrokes land in a live session.
    private func closeFindBarIfOpen() {
        guard findBar != nil else { return }
        toggleFindBar()   // removes the bar, clears the search, restores focus
    }

    /// Live-apply font changes to every pane. Cheap + idempotent: every pref
    /// write fires this, so compare before assigning (SwiftTerm's font setter
    /// recalculates cell metrics and triggers a resize cascade).
    @objc private func preferencesDidChange() {
        if !OpusPreferences.shared.autoShowMediaReplies {
            for pane in tabPanes.joined() { pane.mediaReplies.dismiss() }
        }
        let layout = OpusPreferences.shared.chromeLayout
        if layout != chromeLayout {
            applyChromeLayout(layout)
            layoutSubtreeIfNeeded()
        }
        guard reader == nil else { return }
        let newFont = OpusPreferences.shared.resolvedTerminalFont()
        for paneList in tabPanes {
            for pane in paneList {
                let t = pane.terminal
                if t.font.fontName != newFont.fontName || t.font.pointSize != newFont.pointSize {
                    t.font = newFont
                }
            }
        }
    }

    private func bootstrapFirstTab() {
        if useSharedTab0 {
            ClaudeBackend.shared.startIfNeeded()
            let pane0 = TabPane.makeShared(frame: terminalArea.bounds, panel: nil, container: self)
        // Registered for hook attribution: the pid reader is a closure
        // because the PTY child does not exist yet at this point.
        ClaudeStateStore.shared.registerPane(
            ObjectIdentifier(pane0.terminal), shellPid: { [weak pane0] in pane0?.shellPid ?? 0 })
            styleTerminal(pane0.terminal)
            terminalArea.addSubview(pane0.terminal)
            tabs.append(pane0.terminal)
            tabPanes.append([pane0])
            tabActivePaneIndex.append(0)
            tabTitles.append("Claude")
            recordPendingSpawn(pane0)
            // Lot 3, Task 6: startIfNeeded() no-ops when ANOTHER container
            // already triggered the spawn (ClaudeBackend.shared is a
            // singleton — MainTerminalWindow's container is built lazily,
            // often well after the panel's own bootstrap already spawned and
            // its .claudeBackendDidSpawn notification already fired and is
            // long gone). This container's own `sharedBackendDidSpawn`
            // observer (registered further down in init, after
            // bootstrapFirstTab runs) only catches FUTURE spawns — it can't
            // retroactively see one that already happened. Reading
            // currentSessionId directly here, synchronously, closes that gap
            // for every container regardless of construction order.
            if let sessionId = ClaudeBackend.shared.currentSessionId {
                ClaudeStateStore.shared.bindSession(paneToken: ObjectIdentifier(pane0.terminal), sessionId: sessionId)
            }
        } else {
            let pane0 = TabPane.makePrivate(frame: terminalArea.bounds, panel: nil, container: self)
        // Registered for hook attribution: the pid reader is a closure
        // because the PTY child does not exist yet at this point.
        ClaudeStateStore.shared.registerPane(
            ObjectIdentifier(pane0.terminal), shellPid: { [weak pane0] in pane0?.shellPid ?? 0 })
            styleTerminal(pane0.terminal)
            terminalArea.addSubview(pane0.terminal)
            pane0.start()
            tabs.append(pane0.terminal)
            tabPanes.append([pane0])
            tabActivePaneIndex.append(0)
            tabTitles.append("Claude")
            recordPendingSpawn(pane0)
            bindKnownSession(pane0)
        }
    }

    // MARK: Public API (called by the host)

    var activePane: TabPane? {
        guard tabPanes.indices.contains(activeTabIndex) else { return nil }
        let panes = tabPanes[activeTabIndex]
        if let fr = window?.firstResponder as? TerminalView,
           let p = panes.first(where: { $0.terminal === fr }) { return p }
        let saved = tabActivePaneIndex.indices.contains(activeTabIndex) ? tabActivePaneIndex[activeTabIndex] : 0
        guard panes.indices.contains(saved) else { return panes.first }
        return panes[saved]
    }

    var activeTerminal: TerminalView? { activePane?.terminal }

    func toggleClaudeHistory() {
        guard activePane?.isCodex != true else { return }
        PromptPalettePanel.shared.toggle()
    }

    func resumeConversation() {
        if activePane?.isCodex == true {
            spawnNewTab(codex: .resume(nil))
        } else {
            SessionSwitcherPanel.shared.toggle()
        }
    }

    /// Opens a private tab and returns the new conversation's session id
    /// (the bridge handle for Codex). `codeMode` selects Claude Code's code
    /// mode and `prompt` is the task the new process starts on. The bridge
    /// passes activate: false so the current tab keeps the keyboard.
    @discardableResult
    func spawnNewTab(codeMode: Bool = false, prompt: String? = nil, activate: Bool = true,
                     codex: CodexLaunch? = nil) -> String? {
        let pane = TabPane.makePrivate(frame: terminalFrame(), panel: nil, container: self,
                                       codeMode: codeMode, prompt: prompt, codex: codex)
        registerClaudePane(pane)
        styleTerminal(pane.terminal)
        pane.terminal.isHidden = true
        terminalArea.addSubview(pane.terminal)
        pane.start()
        tabs.append(pane.terminal)
        tabPanes.append([pane])
        readingTabs.append(OpusPreferences.shared.startInReadingMode && codex != .resume(nil))
        tabActivePaneIndex.append(0)
        tabTitles.append(pane.title)
        recordPendingSpawn(pane)
        bindKnownSession(pane)
        if activate {
            switchTab(to: tabs.count - 1)
        } else {
            updateTabIndicator()
        }
        return pane.wrapper?.sessionId
    }

    // MARK: Bridge (opus-attach ask)

    /// The private pane running this session, if this container has one. The
    /// shared pane is never returned: the bridge does not write into tab 0.
    func privatePane(forSession sessionId: String) -> TabPane? {
        tabPanes.joined().first { $0.wrapper?.sessionId == sessionId }
    }

    /// True when this pane's terminal has the keyboard in a key window.
    func paneHasKeyboardFocus(_ pane: TabPane) -> Bool {
        guard let window, window.isKeyWindow else { return false }
        return window.firstResponder === pane.terminal || (readingPane === pane && window.firstResponder === reader?.prompt)
    }

    /// Types a prompt into one pane and submits it: pasted as one block, then
    /// Return a beat later, so the Return is a key press of its own.
    func submitPrompt(_ text: String, to pane: TabPane) {
        guard let wrapper = pane.wrapper else { return }
        let session = wrapper.sessionId
        let enabled = pane.isCodex || pane.terminal.terminalInputStateSnapshot()?.bracketedPasteMode == true
        Self.submitPrompt(text, bracketed: enabled) { [weak wrapper] bytes in
            guard let wrapper, wrapper.sessionId == session else { return }
            wrapper.sendInput(bytes: bytes)
        }
    }

    static func submitPrompt(_ text: String, bracketed: Bool, send: @escaping (ArraySlice<UInt8>) -> Void) {
        if !text.isEmpty { send(ArraySlice(bracketedPaste(text, enabled: bracketed))) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            send(ArraySlice<UInt8>([0x0D]))
        }
    }

    func closeActivePane() {
        guard let pane = activePane else { return }
        closePane(pane)
    }

    /// Restart the session backing the ACTIVE pane: the shared backend when
    /// the shared pane has focus, that pane's private claude otherwise.
    func restartActiveSession() {
        guard let pane = activePane else {
            ClaudeBackend.shared.restart(resume: false)
            return
        }
        closeFindBarIfOpen()
        if reader != nil { toggleReading() }
        if let wrapper = pane.wrapper {
            hideDeadOverlay(forPane: pane)   // stale overlay would eat the fresh TUI
            wrapper.restartFresh()
        } else {
            ClaudeBackend.shared.restart(resume: false)
        }
    }

    // MARK: Tab index arithmetic

    /// Pure index arithmetic for tab removal: shift down when a lower-index
    /// tab disappears, clamp when the active tab itself (or the tail) went.
    static func activeTabIndexAfterClosing(_ closed: Int, active: Int, newCount: Int) -> Int {
        var a = active
        if closed < a { a -= 1 }
        if a >= newCount { a = max(0, newCount - 1) }
        return a
    }

    func closePane(_ pane: TabPane, force: Bool = false) {
        guard let tabIdx = tabPanes.firstIndex(where: { panes in panes.contains(where: { $0 === pane }) }),
              let paneIdx = tabPanes[tabIdx].firstIndex(where: { $0 === pane }) else { return }

        // Don't let the user kill the shared pane in tab 0 via Cmd+W — that's
        // the session mirrored with Terminal.app via opus-attach. `force:true`
        // bypass is reserved for internal lifecycle (shared backend death with
        // other tabs alive).
        if tabIdx == 0 && pane.wrapper == nil && !force { return }

        // Both guards above have resolved (a pane WILL actually close from
        // here on) — safe to close the bar without leaving a stray side
        // effect on either early-return path.
        closeFindBarIfOpen()
        // Cockpit (Lot 3, Task 7): the pane set is about to change — disarm
        // broadcast unconditionally (simplest correct rule; covers every
        // call site, including `handlePrivateTabTerminated`'s closePane
        // calls for a pane dying in a BACKGROUND tab, not just Cmd+W on the
        // active one). Runs before the pane is actually removed below, so
        // if it belonged to the active tab, refreshBroadcastBorders still
        // sees it in `tabPanes[activeTabIndex]` and clears its border too.
        broadcastArmed = false

        if readingPane === pane { endReading() }
        pane.terminate()

        let view = pane.terminal
        let parent = view.superview
        // Order matters: drop from arranged list first (NSSplitView keeps its
        // internal constraints in sync), then detach from the view hierarchy,
        // then redistribute remaining panes evenly.
        if let parentSplit = parent as? NSSplitView {
            parentSplit.removeArrangedSubview(view)
            view.removeFromSuperview()
            parentSplit.adjustSubviews()
        } else {
            view.removeFromSuperview()
        }
        tabPanes[tabIdx].remove(at: paneIdx)

        if tabPanes[tabIdx].isEmpty {
            // The tab itself has nothing left to show — drop it.
            tabs[tabIdx].removeFromSuperview()
            tabs.remove(at: tabIdx)
            readingTabs.remove(at: tabIdx)
            tabPanes.remove(at: tabIdx)
            tabActivePaneIndex.remove(at: tabIdx)
            tabTitles.remove(at: tabIdx)
            activeTabIndex = Self.activeTabIndexAfterClosing(
                tabIdx, active: activeTabIndex, newCount: tabs.count)
            switchTab(to: activeTabIndex)
        } else {
            // Refocus a neighbor pane in the same tab.
            let newIdx = min(paneIdx, tabPanes[tabIdx].count - 1)
            tabActivePaneIndex[tabIdx] = newIdx
            if activeTabIndex == tabIdx {
                window?.makeFirstResponder(tabPanes[tabIdx][newIdx].terminal)
            }
            refreshAttachments()
            refreshActiveTabTitle()
            // The tab's active pane just changed (the closed split may have
            // been the one carrying the dot) — recompute its dot from the
            // now-focused sibling's session instead of leaving the stale one
            // painted until some unrelated future event happens to repaint it.
            refreshTabBarStates()
        }

        // The tab's session set just shrank, and the drawer aggregates that
        // set. Without this the closed pane's artifacts stayed listed until
        // some later event happened to refresh, which read as the drawer
        // remembering a pane that no longer exists. refreshArtifacts notices
        // the set changed and rebuilds from what is left.
        refreshReplyDrawer()
        refreshArtifacts()
        if reader == nil { restoreReading() }
        if let activePane { offerMediaReply(in: activePane) }
    }

    func splitActivePane(vertical: Bool) {
        endReading()
        guard let oldPane = activePane,
              tabPanes.indices.contains(activeTabIndex) else { return }
        closeFindBarIfOpen()
        // Cockpit (Lot 3, Task 7): the pane set is about to change — disarm
        // broadcast unconditionally, same rule as `closePane`.
        broadcastArmed = false

        let oldView = oldPane.terminal
        let parent = oldView.superview
        // Inherit oldView's frame so the new pane never starts at zero size —
        // NSSplitView would briefly hand a 0×0 child to SwiftTerm otherwise,
        // and its size-change calc can produce negative cols/rows during that
        // first layout pass (which is what makes the UInt16 conversion crash).
        // A split keeps its tab's mode.
        let newPane = TabPane.makePrivate(frame: oldView.frame, panel: nil, container: self,
                                          codeMode: oldPane.codeMode, codex: oldPane.isCodex ? .interactive : nil)
        registerClaudePane(newPane)
        styleTerminal(newPane.terminal)
        newPane.start()
        recordPendingSpawn(newPane)
        bindKnownSession(newPane)

        if let parentSplit = parent as? NSSplitView, parentSplit.isVertical == vertical {
            // Same axis — extend the existing split.
            let idx = (parentSplit.arrangedSubviews.firstIndex(of: oldView) ?? 0) + 1
            parentSplit.insertArrangedSubview(newPane.terminal, at: idx)
            parentSplit.adjustSubviews()
        } else if let parentSplit = parent as? NSSplitView {
            // Different axis — wrap old pane in a perpendicular split. NSSplitView
            // doesn't auto-redistribute when we remove and re-insert: removing
            // newPane1 lets sharedTerminal stretch to full width, then the inner
            // gets 0 width on insertion (looks like "Cmd+Shift+D cancelled Cmd+D").
            // adjustSubviews() forces an even split again.
            let idx = parentSplit.arrangedSubviews.firstIndex(of: oldView) ?? 0
            parentSplit.removeArrangedSubview(oldView)
            oldView.removeFromSuperview()
            let inner = OpusSplitView(frame: oldView.frame)
            inner.isVertical = vertical
            inner.addArrangedSubview(oldView)
            inner.addArrangedSubview(newPane.terminal)
            parentSplit.insertArrangedSubview(inner, at: idx)
            parentSplit.adjustSubviews()
            inner.adjustSubviews()
        } else {
            // Old view is the tab's top-level — promote it inside a new NSSplitView.
            let root = OpusSplitView(frame: oldView.frame)
            root.isVertical = vertical
            root.autoresizingMask = oldView.autoresizingMask
            oldView.removeFromSuperview()
            root.addArrangedSubview(oldView)
            root.addArrangedSubview(newPane.terminal)
            terminalArea.addSubview(root)
            tabs[activeTabIndex] = root
            root.adjustSubviews()
        }

        tabPanes[activeTabIndex].append(newPane)
        tabActivePaneIndex[activeTabIndex] = tabPanes[activeTabIndex].count - 1
        window?.makeFirstResponder(newPane.terminal)
        refreshAttachments()
        refreshActiveTabTitle()
        refreshTabBarStates()
        refreshReplyDrawer()
        refreshArtifacts()
        restoreReading()
    }

    func switchTab(to index: Int) {
        guard tabs.indices.contains(index) else { return }
        endReading()
        closeFindBarIfOpen()
        // Cockpit (Lot 3, Task 7): any tab change disarms broadcast. This
        // MUST run before `activeTabIndex` is reassigned below — disarming
        // (broadcastArmed's didSet → refreshBroadcastBorders) needs to see
        // the OLD activeTabIndex so it clears the border on the tab being
        // LEFT, not the one being switched to.
        broadcastArmed = false

        // Before we leave the current tab, remember which pane has focus so we
        // can restore it next time the user comes back.
        let prev = activeTabIndex
        if tabPanes.indices.contains(prev),
           let fr = window?.firstResponder as? TerminalView,
           let paneIdx = tabPanes[prev].firstIndex(where: { $0.terminal === fr }) {
            tabActivePaneIndex[prev] = paneIdx
        }

        for (i, view) in tabs.enumerated() { view.isHidden = (i != index) }
        activeTabIndex = index
        refreshActiveTabTitle()
        updateTabIndicator()

        guard tabPanes.indices.contains(index) else { return }
        let panes = tabPanes[index]
        if panes.first?.isCodex == true, tabStrip.states.indices.contains(index),
           [.needsInput, .done].contains(tabStrip.states[index]),
           let target = panes.firstIndex(where: { $0.wrapper?.codexMonitor?.activity == tabStrip.states[index] }) {
            tabActivePaneIndex[index] = target
        }
        let savedIdx = tabActivePaneIndex.indices.contains(index) ? tabActivePaneIndex[index] : 0
        guard panes.indices.contains(savedIdx) else { return }
        let pane = panes[savedIdx]
        window?.makeFirstResponder(pane.terminal)
        if paneActivity(pane) == .needsInput { readingTabs[index] = false }
        refreshAttachments()
        restoreReading()
        statusBar.usage = pane.isCodex ? [] : usageWindows
        if pane.isCodex {
            pane.wrapper?.codexMonitor?.markSeen()
            refreshTabBarStates()
        }

        // The user is now looking at this pane — a `.done`/`.needsInput`
        // dot on it has been "read"; clear it back to idle.
        if let sessionId = sessionId(for: pane) {
            ClaudeStateStore.shared.markSeen(sessionId: sessionId)
        }

        // Shared pane → push its dimensions back to the broadcast PTY.
        if pane.wrapper == nil {
            let size = pane.terminal.terminalDimensions
            ClaudeBackend.shared.setPrimarySize(cols: UInt16(size.cols), rows: UInt16(size.rows))
        }

        // The active tab just changed — refresh the context meter now
        // rather than leaving the PREVIOUS tab's stale reading on screen
        // for up to 10s (the periodic timer alone would otherwise let a
        // just-switched-to tab show a flatly wrong bar/tooltip). Deviation
        // beyond the controller spec's literal "10s Timer" wording, kept
        // because a stale-tab bar is a real, easily-hit correctness gap,
        // not a hypothetical.
        refreshContextMeter()
        refreshMemory()
        // Same reasoning for the reply drawer (v1.6 backlog Task 3): without
        // this, switching from a tab bound to session A to a tab bound to
        // session B while the drawer is open would keep showing A's tasks
        // for up to 5s. No-ops when the drawer is closed.
        refreshReplyDrawer()
        // Same again for the artifacts drawer, whose own timer is 1.5s.
        // Safe only because refreshArtifacts now resolves the session and
        // resets identity ABOVE its in-flight guard: before that, this call
        // landing during the first (slow) read of a transcript would have
        // returned without resetting, and a switch to a pane with no bound
        // session would have kept the old id and offset. No-ops when the
        // drawer is closed.
        refreshArtifacts()
        offerMediaReply(in: pane)
    }

    /// True when `text`, once whitespace-trimmed, is nothing but the "❯ "
    /// prompt marker `jumpToPreviousPrompt`/`jumpToNextPrompt` search for
    /// (Cmd+Up/Down). Static + pure so it's unit-testable without a live
    /// TerminalView/selection.
    static func isPromptMarkerSelection(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines) == "❯"
    }

    /// FINDING (a), v1.6 backlog task-1 fix round: `deliver(bytes:)` writes
    /// raw UTF-8 straight to the PTY, so every `\n` inside pasted (or
    /// palette-inserted, or Cmd+Ctrl+S-sent) multi-line text lands exactly
    /// like the user pressing Return between each line — claude submits at
    /// the first newline instead of receiving the whole block. Real
    /// terminals avoid this with the "bracketed paste" protocol (xterm mode
    /// 2004): wrap the pasted text in `ESC[200~` / `ESC[201~` so a
    /// bracketed-paste-aware reader (claude's TUI) knows the newlines inside
    /// are DATA, not keystrokes, and doesn't submit until the user actually
    /// presses Return themselves afterward.
    ///
    /// Shells and custom programs may print the markers literally. Only
    /// dedicated TUI inputs such as a Codex follow-up or an image use the
    /// protocol independently of SwiftTerm's mode snapshot.
    ///
    /// Sanitizes exactly one thing out of `text` before wrapping: a literal
    /// `ESC[201~` (the END-paste marker) embedded IN the payload. The
    /// bracketed-paste wire protocol has no way to escape that exact byte
    /// sequence — ANY bracketed-paste-aware reader ends the paste at the
    /// FIRST `ESC[201~` it sees, whether that's our real closing marker or
    /// one that happens to already be sitting inside the text (e.g. a
    /// terminal transcript the user previously copied, or a stray history
    /// entry). Left in, it would prematurely close our wrapper and dump
    /// everything after it — INCLUDING the real trailing `ESC[201~` and any
    /// following keystrokes — as live, unwrapped input, which can include a
    /// literal Return: exactly the auto-submit bug this function exists to
    /// close, just relocated mid-paste instead of at the first `\n`. No
    /// other byte is touched — a bare, unpaired ESC is left exactly as
    /// typed/pasted. That is LESS aggressive than what mainstream terminal
    /// emulators actually do on paste: xterm's `disallowedPasteControls`
    /// filters ESC by default, Alacritty strips every `\x1b` byte from a
    /// bracketed paste, and VTE-based terminals filter C0 controls outright.
    /// Opus deliberately does none of that — pasting an ANSI-colored
    /// transcript is a normal thing to do here — and special-cases only this
    /// one 6-byte terminator, because it's indistinguishable, on the wire,
    /// from our own closing marker.
    ///
    /// Fix round (finding F1): stripping the marker is done to a FIXPOINT —
    /// a single `replacingOccurrences` pass is not enough, because removing
    /// one match can splice the surrounding bytes into a NEW match.
    /// `"\u{1B}[20" + "\u{1B}[201~" + "1~"` demonstrates it: one pass removes
    /// the middle (real) occurrence and concatenates its neighbors into
    /// `"\u{1B}[201~"` — a freshly-assembled end marker that a single pass
    /// leaves behind. Looping until `payload` no longer contains the marker
    /// closes that hole; each pass can only ever shrink `payload`, so this
    /// always terminates.
    static func bracketedPaste(_ text: String, enabled: Bool) -> [UInt8] {
        guard enabled else { return Array(text.utf8) }
        let endMarker = "\u{1B}[201~"
        var payload = text
        while payload.contains(endMarker) {
            payload = payload.replacingOccurrences(of: endMarker, with: "")
        }
        let start: [UInt8] = [0x1B, 0x5B, 0x32, 0x30, 0x30, 0x7E]  // ESC [ 2 0 0 ~
        let end: [UInt8]   = [0x1B, 0x5B, 0x32, 0x30, 0x31, 0x7E]  // ESC [ 2 0 1 ~
        return start + Array(payload.utf8) + end
    }

    func copySelectionToPasteboard() {
        guard let terminal = activeTerminal else { return }
        let selection = terminal.getSelection()
        // Cockpit (Lot 3, sticky-selection fix): Cmd+Up/Down prompt jump
        // does a findPrevious/findNext("❯ ") under the hood, which leaves
        // that match selected — SwiftTerm never auto-clears a selection on
        // streaming output, so it sticks until the user clicks the
        // terminal. Without the isPromptMarkerSelection check, every Cmd+C
        // after a jump would copy the prompt glyph instead of sending the
        // Ctrl-C interrupt. A real user selection never trims down to
        // exactly "❯", so this can't shadow an intentional copy.
        guard let text = selection, !text.isEmpty, !Self.isPromptMarkerSelection(text) else {
            // Cockpit (Lot 3, Task 7 fix round 1): route the empty-selection
            // interrupt through `deliver(bytes:)` so it becomes a
            // bulk-interrupt of every pane in the active tab while armed,
            // instead of silently hitting only this one.
            deliver(bytes: ArraySlice<UInt8>([0x03]))
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func pasteFromPasteboard() {
        if let input = AttachmentInput.read(.general) { receive(input) }
    }

    func receive(_ input: AttachmentInput, template: String? = nil, drop: Bool = false) {
        guard let pane = activePane else { return }
        let sources: [Attachment.Source]
        switch input {
        case .text(let text):
            let payload = AppDelegate.composeSendPayload(template: template ?? "", clipboard: text)
            sendToActivePane(payload)
            return
        case .files(let urls):
            guard pane.acceptsAttachments else {
                let text = urls.map { OpusPreferences.shellSingleQuoted($0.path) }.joined(separator: " ")
                sendToActivePane(AppDelegate.composeSendPayload(template: template ?? "", clipboard: text) + (drop ? " " : ""))
                return
            }
            sources = urls.map(Attachment.Source.file)
        case .image(let bytes):
            guard pane.acceptsAttachments else { NSSound.beep(); return }
            sources = [.screenshot(bytes)]
        }
        broadcastArmed = false
        if reader == nil { drawerDock?.show(.none) }
        focusInput()
        syncAttachmentFocus()
        pane.attachments.add(sources, template: template)
    }

    func discardAttachments(_ wrapper: PrivateTerminalTab) {
        guard let pane = tabPanes.joined().first(where: { $0.wrapper === wrapper }) else { return }
        pane.attachments.clear()
        pane.insertedInTerminal = false
        if pane === readingPane { toggleReading() }
    }

    func syncAttachmentFocus() {
        guard tabPanes.indices.contains(activeTabIndex),
              let index = tabPanes[activeTabIndex].firstIndex(where: { $0.terminal === window?.firstResponder })
        else { return }
        if tabActivePaneIndex[activeTabIndex] != index {
            tabActivePaneIndex[activeTabIndex] = index
            refreshActiveTabTitle()
            refreshTabBarStates()
            refreshReplyDrawer()
            refreshAttachments()
            offerMediaReply(in: tabPanes[activeTabIndex][index])
        }
    }

    @objc private func attachmentsChanged(_ note: Notification) {
        if let draft = note.object as? AttachmentDraft, draft === activePane?.attachments { refreshAttachments() }
    }

    private func refreshAttachments() {
        let entries = activePane?.attachments.entries ?? []
        if !previewFromReply, !entries.contains(where: { $0.item?.url == previewURL }) { dismissAttachmentPreview() }
        shelf.isHidden = entries.isEmpty
        shelfHeight.constant = entries.isEmpty ? 0 : AttachmentShelf.height
        shelf.display(entries)
    }

    func handleAttachmentReturn(_ event: NSEvent) -> Bool {
        guard let pane = activePane, window?.firstResponder === pane.terminal,
              !pane.terminal.hasMarkedText() else { return false }
        switch attachmentReturn.action(pending: !pane.attachments.entries.isEmpty, repeating: event.isARepeat) {
        case .pass: return false
        case .consume: return true
        case .insert: insertAttachments(); return true
        }
    }

    private func insertAttachments() {
        guard let pane = activePane, pane.shellPid > 0,
              let chunks = pane.attachments.takePastes(codex: pane.isCodex) else { NSSound.beep(); return }
        broadcastArmed = false
        focusInput()
        if reader != nil {
            pane.insertedInTerminal = true
            updateReadingStatus()
        }
        for text in chunks {
            let bytes = ArraySlice(Self.bracketedPaste(text, enabled: true))
            if let wrapper = pane.wrapper { wrapper.sendInput(bytes: bytes) }
            else { ClaudeBackend.shared.send(data: bytes) }
        }
    }

    private func sendToActivePane(_ text: String) {
        if let reader { reader.prompt.insertText(text, replacementRange: reader.prompt.selectedRange()) }
        else { deliverAsPaste(text) }
    }

    func insertIntoActivePane(_ text: String) {
        guard activePane?.isCodex != true else { return }
        sendToActivePane(text)
    }

    /// Cockpit (Lot 3, Task 7 fix round 1) — the delivery point for input
    /// that does NOT arrive as a keystroke and must NEVER be interpreted as
    /// pasted text: the empty-selection Ctrl-C interrupt in
    /// `copySelectionToPasteboard` is the ONLY caller left after the FINDING
    /// (a) fix round (below) split paste/drop/palette/Cmd+Ctrl+S off into
    /// `deliverAsPaste`. An interrupt is a single control byte (0x03), not a
    /// paste — bracketed-paste-wrapping it would be nonsensical (and could
    /// even suppress the interrupt if the reader treated it as paste
    /// content instead of a signal-generating key), so this stays exactly as
    /// it was: raw bytes, straight to the target(s), no wrapping decision at
    /// all. Broadcasts to every pane of the active tab when armed, otherwise
    /// single-target routes to the active pane (private wrapper, or the
    /// shared backend as a fallback when there's no active pane at all).
    ///
    /// This is a SEPARATE chokepoint from the keystroke path
    /// (`send(source:data:)` / `interceptForBroadcast`, driven by
    /// `TerminalViewDelegate`): paste/drop/interrupt never go through a
    /// `TerminalViewDelegate` — they call straight into the active pane's
    /// wrapper/backend — which is exactly why they used to bypass the
    /// broadcast check entirely (Fix round 1).
    private func deliver(bytes: ArraySlice<UInt8>) {
        if broadcastArmed {
            broadcast(data: bytes)
        } else if let wrapper = activePane?.wrapper {
            wrapper.sendInput(bytes: bytes)
        } else {
            ClaudeBackend.shared.send(data: bytes)
        }
    }

    /// Can't just compute wrapped bytes once and hand them to
    /// `deliver(bytes:)`/`broadcast(data:)`: `deliver(bytes:)` takes bytes
    /// that are already final, but bracketed-paste wrapping depends on the
    /// TARGET's `bracketedPasteMode` — which, while broadcast is armed, is a
    /// property of EACH pane individually (point 5 of the fix brief). Every
    /// pane owns its own SwiftTerm `Terminal`, so every pane negotiates mode
    /// 2004 independently: one pane's claude can be sitting at a prompt with
    /// paste mode on while a sibling pane is mid-transition (spawning,
    /// restarting, or simply a claude build that hasn't sent `CSI ?2004h`
    /// yet) with the mode still off. Computing `enabled` once from
    /// `activeTerminal`/`activePane` and reusing that one decision for every
    /// pane would silently mis-wrap any pane whose mode disagrees with the
    /// active one:
    ///   - wrapping bytes meant for a mode-off pane makes `ESC[200~`/
    ///     `ESC[201~` show up as literal garbage characters in that pane;
    ///   - NOT wrapping bytes meant for a mode-on pane reintroduces the
    ///     exact submit-at-first-newline bug this fix exists to close, just
    ///     for that one pane.
    /// So this re-derives the same "broadcast when armed, else single
    /// active-pane target, else the shared backend with no terminal to
    /// query" shape `deliver(bytes:)` uses, but asks each TARGET pane's own
    /// `terminalInputStateSnapshot()?.bracketedPasteMode` — via the per-pane
    /// `broadcast(bytesForPane:)` overload below for the armed case, and
    /// directly against `pane` for the single-target case — instead of
    /// asking once up front.
    private func deliverAsPaste(_ text: String) {
        guard !text.isEmpty else { return }
        if broadcastArmed {
            broadcast { pane in
                let enabled = pane.terminal.terminalInputStateSnapshot()?.bracketedPasteMode ?? false
                return ArraySlice(Self.bracketedPaste(text, enabled: enabled))
            }
        } else if let pane = activePane {
            let enabled = pane.terminal.terminalInputStateSnapshot()?.bracketedPasteMode ?? false
            let bytes = ArraySlice(Self.bracketedPaste(text, enabled: enabled))
            if let wrapper = pane.wrapper {
                wrapper.sendInput(bytes: bytes)
            } else {
                ClaudeBackend.shared.send(data: bytes)
            }
        } else {
            // No resolvable pane means no terminal to query — same edge
            // case `deliver(bytes:)` hits when `activePane` is nil (e.g. no
            // tab has finished bootstrapping yet). With no target to ask,
            // there's no way to know whether wrapping is safe, so this
            // matches `deliver(bytes:)`'s always-unwrapped fallback exactly:
            // plain UTF-8 bytes, straight to the shared backend.
            ClaudeBackend.shared.send(data: ArraySlice(Array(text.utf8)))
        }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        sender.draggingPasteboard.availableType(from: AttachmentInput.mediaTypes) == nil ? [] : .copy
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        draggingEntered(sender) == .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let input = AttachmentInput.read(sender.draggingPasteboard),
              tabPanes.indices.contains(activeTabIndex) else { return false }
        if reader == nil, let pane = tabPanes[activeTabIndex].first(where: {
            $0.terminal.bounds.contains($0.terminal.convert(sender.draggingLocation, from: nil))
        }) {
            window?.makeFirstResponder(pane.terminal)
            syncAttachmentFocus()
        }
        receive(input, drop: true)
        return true
    }

    func refreshActiveTabTitle() {
        guard tabPanes.indices.contains(activeTabIndex),
              tabActivePaneIndex.indices.contains(activeTabIndex) else { return }
        let idx = tabActivePaneIndex[activeTabIndex]
        let panes = tabPanes[activeTabIndex]
        guard panes.indices.contains(idx) else { return }
        tabTitles[activeTabIndex] = panes[idx].title
        tabStrip.titles = tabTitles
    }

    func updateTabIndicator() {
        tabStrip.titles = tabTitles
        tabStrip.activeIndex = activeTabIndex
        refreshTabBarStates()
    }

    // MARK: Cockpit — pane↔session binding, tab-bar dots, precise notifications

    /// Hook attribution reads the pid through a closure because the PTY
    /// child does not exist when the pane is registered.
    private func registerClaudePane(_ pane: TabPane) {
        guard !pane.isCodex else { return }
        ClaudeStateStore.shared.registerPane(
            ObjectIdentifier(pane.terminal), shellPid: { [weak pane] in pane?.shellPid ?? 0 })
    }

    /// Register a just-spawned pane with the GLOBAL binding registry
    /// (`ClaudeStateStore`, shared by every TerminalContainerView — see its
    /// doc comment for why this moved out of per-container storage). Called
    /// from every pane-spawn call site: bootstrapFirstTab's two branches,
    /// spawnNewTab, splitActivePane.
    private func recordPendingSpawn(_ pane: TabPane) {
        guard !pane.isCodex else { return }
        ClaudeStateStore.shared.registerPendingSpawn(paneToken: ObjectIdentifier(pane.terminal))
    }

    /// Direct-bind (Lot 3, Task 6): a private pane's session id is known the
    /// instant it's minted (`PrivateTerminalTab.sessionId`), without waiting
    /// on a SessionStart hook. Called right after `pane.start()` at every
    /// private-pane spawn site. No-ops for the shared pane (`pane.wrapper ==
    /// nil`) — that one's id comes from `ClaudeBackend` itself, bound via
    /// `sharedBackendDidSpawn` below instead, since the container doesn't
    /// own that spawn. `recordPendingSpawn` is still called too at every
    /// site (belt and braces) — see `ClaudeStateStore`'s doc comment on why
    /// a redundant pending entry for an already-bound pane is harmless.
    private func bindKnownSession(_ pane: TabPane) {
        guard !pane.isCodex, let wrapper = pane.wrapper else { return }
        ClaudeStateStore.shared.bindSession(paneToken: ObjectIdentifier(pane.terminal), sessionId: wrapper.sessionId)
    }

    /// The sessionId bound to `pane` — direct-bound at spawn/restart time
    /// (`bindKnownSession`, `sharedBackendDidSpawn`, `PrivateTerminalTab.restart`)
    /// for every known-id case, or matched by the spawn-order FIFO heuristic
    /// as a fallback for the one unknown-id case (`.continueMostRecent`) —
    /// see `ClaudeStateStore.bindOldestPendingSpawn`'s doc comment. Entries
    /// for closed panes are never pruned from that store — see
    /// `ClaudeStateStore.paneSessionIds`'s doc comment (where the storage
    /// lives) for why stale entries are accepted as harmless for v1.
    private func sessionId(for pane: TabPane) -> String? {
        guard !pane.isCodex else { return nil }
        return ClaudeStateStore.shared.sessionId(forPaneToken: ObjectIdentifier(pane.terminal))
    }

    /// One PaneActivity per tab, reflecting that tab's ACTIVE pane's bound
    /// session — an unbound pane (no direct bind yet, and the FIFO fallback
    /// hasn't matched a SessionStart to it either) reads as `.idle`, same as
    /// a session with no events at all.
    /// The code mode marker of each tab: a tab is in code mode when its first
    /// pane is (a split keeps its tab's mode).
    private func refreshTabCodeModes() {
        tabStrip.codexTabs = tabPanes.map { $0.first?.isCodex == true }
        tabStrip.codeModes = tabPanes.map { $0.first?.codeMode ?? false }
    }

    func refreshTabBarStates() {
        refreshTabCodeModes()
        tabStrip.states = tabPanes.indices.map { tabIdx -> PaneActivity in
            let panes = tabPanes[tabIdx]
            let idx = tabActivePaneIndex.indices.contains(tabIdx) ? tabActivePaneIndex[tabIdx] : 0
            guard panes.indices.contains(idx) else { return .idle }
            if panes[idx].isCodex {
                return ClaudeAvatar.strongest(panes.compactMap { $0.wrapper?.codexMonitor?.activity })
            }
            guard let sessionId = sessionId(for: panes[idx]) else { return .idle }
            return ClaudeStateStore.shared.state(forSessionId: sessionId)
        }
        // Mirror the ACTIVE tab's state into the status bar tooltip's
        // activity line, on the same refresh path as tabStrip.states itself,
        // so every existing call site that keeps the tab-bar dots current
        // (paneActivityChanged, closePane, markActiveTabSeen,
        // updateTabIndicator) keeps this one current for free too.
        for index in tabStrip.states.indices where tabStrip.states[index] == .needsInput && readingTabs.indices.contains(index) {
            readingTabs[index] = false
        }
        updateReadingStatus()
        activeActivity = tabStrip.states.indices.contains(activeTabIndex) ? tabStrip.states[activeTabIndex] : .idle
        MenuBarAvatar.shared.report(tabStrip.states, from: self, titles: tabStrip.titles, codex: tabStrip.codexTabs,
                                    describe: { [weak self] index in self?.tabStrip.stateLine(forTab: index) }) { [weak self] index in
            self?.switchTab(to: index)
        }
        // Task 6 follow-up: this is the activity-only refresh path — it can
        // fire (e.g. a hook event flips .idle → .working) without the
        // context-meter timer having run at all, so the tooltip needs its
        // own recompose here too, not just from applyContextMeterResult.
        updateStatusRailTooltip()
    }

    @objc private func paneActivityChanged() {
        refreshTabBarStates()
        refreshMemory()
        // v1.6 backlog Task 3: an immediate refresh on every activity change
        // (prompt submitted, tool used/done, turn ended, …) — per the brief,
        // in addition to the drawer's own 5s timer. No-ops when the drawer
        // is closed (see refreshReplyDrawer's own guard).
        refreshReplyDrawer()
    }

    /// The active tab's active pane, marked as "seen" (clears a `.done`/
    /// `.needsInput` dot back to idle) and repainted. `switchTab` has its
    /// own equivalent inline (it already resolves the target pane as part
    /// of switching); this is for paths that make the SAME tab visible
    /// again WITHOUT going through switchTab — e.g. QuickTerminalPanel.show()
    /// re-summoning the panel onto whatever tab was already active.
    func markActiveTabSeen() {
        guard tabPanes.indices.contains(activeTabIndex) else { return }
        let idx = tabActivePaneIndex.indices.contains(activeTabIndex) ? tabActivePaneIndex[activeTabIndex] : 0
        let panes = tabPanes[activeTabIndex]
        guard panes.indices.contains(idx) else { return }
        if reader != nil { focusInput() }
        panes[idx].wrapper?.codexMonitor?.markSeen()
        if let sessionId = sessionId(for: panes[idx]) {
            ClaudeStateStore.shared.markSeen(sessionId: sessionId)
        }
        refreshTabBarStates()
    }

    /// The tab title for whichever tab currently owns a pane bound to
    /// `sessionId`. Scans forward via `ClaudeStateStore.sessionId(forPaneToken:)`
    /// per pane rather than needing a reverse (session → pane) lookup on the
    /// store — the store only exposes pane→session lookups, since containers
    /// are the only thing that know the tab/pane structure at all. Empty
    /// string if no live pane is currently bound to this session (its tab
    /// already closed, or the heuristic hasn't matched it yet).
    private func tabTitle(forSessionId sessionId: String) -> String {
        for (tabIdx, panes) in tabPanes.enumerated() {
            if panes.contains(where: { self.sessionId(for: $0) == sessionId }) {
                return tabTitles.indices.contains(tabIdx) ? tabTitles[tabIdx] : ""
            }
        }
        return ""
    }

    @objc private func claudeEventReceived(_ note: Notification) {
        guard let event = note.userInfo?["event"] as? OpusClaudeEvent else { return }
        // Pane↔session binding itself now happens inside ClaudeStateStore's
        // own .opusClaudeEvent observer (it owns the global registry) — this
        // container only needs to react to the RESULT, for notifications.
        notifyIfNeeded(for: event)

        for pane in tabPanes.joined() where sessionId(for: pane) == event.sessionId {
            switch event.kind {
            case .toolUse(let name): pane.lastTool = name
            case .promptSubmitted, .sessionStarted:
                pane.lastTool = nil
                pane.insertedInTerminal = false
            default: break
            }
        }
        updateReadingStatus()

        if OpusPreferences.shared.autoShowMediaReplies {
            switch event.kind {
            case .promptSubmitted, .sessionStarted, .turnEnded, .needsAttention:
                for pane in tabPanes.joined() where sessionId(for: pane) == event.sessionId {
                    pane.mediaReplies.observe(event, directory: pane.launchDirectory)
                    offerMediaReply(in: pane)
                }
            default: break
            }
        }

        // The artifacts drawer is driven by these events rather than by a
        // clock. A tool finishing is the only moment new artifacts can
        // appear, so polling for them was asking a question whose answer had
        // already been delivered. It also had a real cost: every tick
        // reloaded the table, which throws away the selection and killed any
        // open QuickLook preview.
        switch event.kind {
        case .toolDone, .turnEnded, .sessionStarted:
            refreshArtifacts()
        case .promptSubmitted, .toolUse, .needsAttention:
            break
        }
    }

    /// Step 4 — precise per-pane notification. Raises ClaudeAttention's
    /// existing bell path (same gate + 3s debounce as the raw-BEL fallback;
    /// this deliberately does NOT build a second notification pipeline)
    /// whenever an event resolves to `.needsInput`/`.done` for a session
    /// whose pane isn't the one currently on screen, or when no Opus
    /// surface is visible at all.
    private func notifyIfNeeded(for event: OpusClaudeEvent) {
        // `.idle` as the placeholder `current` is safe here: neither
        // outcome we filter for (.needsInput / .done) depends on the prior
        // state — see nextActivity's needsAttention/turnEnded branches.
        // (Only the auth_success/unrecognized-kind branch depends on
        // `current`, and that branch is never one of the two we act on.)
        let resulting = ClaudeStateStore.nextActivity(current: .idle, event: event.kind)
        guard resulting == .needsInput || resulting == .done else { return }

        // Is THIS event's session the one bound to the currently on-screen
        // pane? Compare via the forward (pane → session) lookup rather than
        // needing a reverse one — if the active pane is unbound (nil), this
        // is automatically false, which is the right call: can't prove it's
        // the visible one, so don't suppress on that basis.
        var isVisiblePane = false
        if tabPanes.indices.contains(activeTabIndex) {
            let idx = tabActivePaneIndex.indices.contains(activeTabIndex) ? tabActivePaneIndex[activeTabIndex] : 0
            let panes = tabPanes[activeTabIndex]
            if panes.indices.contains(idx) {
                isVisiblePane = sessionId(for: panes[idx]) == event.sessionId
            }
        }

        // Skip only when this IS the on-screen pane AND Opus itself is
        // visible — everything else (background tab, or Opus backgrounded
        // entirely) falls through to bellReceived, which re-checks
        // isUserLookingAtOpus() itself before doing anything.
        guard !(isVisiblePane && ClaudeAttention.shared.isUserLookingAtOpus()) else { return }

        ClaudeAttention.shared.bellReceived(title: tabTitle(forSessionId: event.sessionId))
    }

    func handlePrivateTabTerminated(_ wrapper: PrivateTerminalTab) {
        // If other live panes exist anywhere in this container, close this
        // pane silently (so the user can keep working in the others). Only
        // when this dying pane is the last live one do we surface the
        // "Session ended" overlay with Start / Close-Opus buttons.
        for paneList in tabPanes {
            if let pane = paneList.first(where: { $0.wrapper === wrapper }) {
                if hasOtherLivePane(excluding: pane) {
                    closePane(pane)
                } else {
                    showDeadOverlay(forPane: pane, isShared: false)
                }
                return
            }
        }
    }

    // MARK: Dead-pane overlay

    /// Keyed by the pane's terminal view (object identity). Holds the overlay
    /// NSView so we can remove it again on restart.
    private var deadOverlays: [ObjectIdentifier: NSView] = [:]

    @objc fileprivate func sharedBackendDidTerminate(_ note: Notification) {
        // Find tab 0's shared pane (no PrivateTerminalTab wrapper).
        guard useSharedTab0,
              tabPanes.indices.contains(0),
              let pane = tabPanes[0].first(where: { $0.wrapper == nil }) else { return }
        // Same multi-vs-last rule as private panes: if anything else is live,
        // drop the shared tab silently (closePane normally protects tab 0, so
        // call the force variant). Only show the overlay when this WAS the
        // user's last live surface.
        if hasOtherLivePane(excluding: pane) {
            closePane(pane, force: true)
        } else {
            showDeadOverlay(forPane: pane, isShared: true)
        }
    }

    /// A deliberate respawn (restart hotkey/menu, shield toggle, overlay
    /// button) makes any visible dead-session overlay stale — dismiss it.
    /// Also the direct-bind point (Lot 3, Task 6) for tab 0's shared pane:
    /// `ClaudeBackend` posts this notification on every spawn (bootstrap AND
    /// every restart) carrying `currentSessionId` in `userInfo["sessionId"]`
    /// whenever it knows it up front (fresh mint or an exact `.resume`) —
    /// bind that id straight to this container's tab-0 pane token instead of
    /// waiting on the SessionStart-hook FIFO. `userInfo["sessionId"]` is
    /// absent exactly when `resumeMode == .continueMostRecent` (claude picks
    /// the id, not us) — in that one case, fall through to `recordPendingSpawn`'s
    /// FIFO entry as before. On a RESTART with a known id, this OVERWRITES
    /// tab 0's existing binding (same token, new id) — see
    /// `ClaudeStateStore.bindSession`'s doc comment for why that's correct:
    /// the old binding pointed at a session that no longer exists.
    @objc private func sharedBackendDidSpawn(_ note: Notification) {
        // The shared tab may now be in code mode, or no longer.
        refreshTabCodeModes()
        guard useSharedTab0,
              tabPanes.indices.contains(0),
              let pane = tabPanes[0].first(where: { $0.wrapper == nil }) else { return }
        pane.attachments.clear()
        pane.insertedInTerminal = false
        if pane === readingPane { toggleReading() }
        hideDeadOverlay(forPane: pane)
        if let sessionId = note.userInfo?["sessionId"] as? String {
            ClaudeStateStore.shared.bindSession(paneToken: ObjectIdentifier(pane.terminal), sessionId: sessionId)
        }
    }

    /// True if any pane other than `excluded` exists in this container and
    /// isn't already showing a dead-session overlay.
    private func hasOtherLivePane(excluding excluded: TabPane) -> Bool {
        for paneList in tabPanes {
            for pane in paneList {
                if pane === excluded { continue }
                let id = ObjectIdentifier(pane.terminal)
                if deadOverlays[id] != nil { continue }   // already dead
                return true
            }
        }
        return false
    }

    private func showDeadOverlay(forPane pane: TabPane, isShared: Bool) {
        if pane === readingPane { toggleReading() }
        pane.attachments.clear()
        let id = ObjectIdentifier(pane.terminal)
        if deadOverlays[id] != nil { return }   // already up

        let overlay = NSView(frame: pane.terminal.bounds)
        overlay.wantsLayer = true
        overlay.autoresizingMask = [.width, .height]
        overlay.layer?.backgroundColor = NSColor(white: 0, alpha: 0.78).cgColor
        // The overlay is always dark; force dark appearance so plain controls
        // (the "Close Opus" button) render light text instead of inheriting the
        // system's light-mode dark text, which is invisible on this background.
        overlay.appearance = NSAppearance(named: .darkAqua)

        let title = NSTextField(labelWithString: "Session ended")
        title.font = NSFont.systemFont(ofSize: 17, weight: .semibold)
        // Was a slightly warmer one-off cream (0.96/0.91/0.82) — unified onto
        // the single OpusTheme.cream token per the harmonization spec.
        title.textColor = OpusTheme.cream
        title.alignment = .center

        let subtitle = NSTextField(labelWithString:
            isShared
                ? "The shared Claude session exited."
                : (pane.isCodex ? "Codex exited in this tab." : "Claude exited in this tab.")
        )
        subtitle.font = NSFont.systemFont(ofSize: 12)
        subtitle.textColor = OpusTheme.cream(0.65)
        subtitle.alignment = .center

        let restartBtn = HoverButton(
            title: "Start new session",
            target: self,
            action: isShared ? #selector(restartSharedFromOverlay(_:))
                             : #selector(restartPrivateFromOverlay(_:))
        )
        restartBtn.bezelStyle = .rounded
        restartBtn.keyEquivalent = "\r"

        let closeBtn = NSButton(
            title: "Close Opus",
            target: self,
            action: #selector(quitOpusFromOverlay)
        )
        closeBtn.bezelStyle = .rounded

        // Claude, asleep above the title.
        let sleeper = ClaudeAvatarView()
        sleeper.color = OpusTheme.cream(0.75)
        sleeper.translatesAutoresizingMaskIntoConstraints = false
        sleeper.widthAnchor.constraint(equalToConstant: 72).isActive = true
        sleeper.heightAnchor.constraint(equalToConstant: 72).isActive = true
        // Pointing at "Start new session" wakes it: eyes open, a hop and a wave.
        restartBtn.onHover = { [weak sleeper] inside in
            sleeper?.color = OpusTheme.cream(inside ? 0.95 : 0.75)
            sleeper?.pose = inside
                ? { time in
                    var ready = ClaudeAvatar.pose(.needsInput, time: time)
                    ready?.asks = false
                    return ready
                }
                : { ClaudeAvatar.sleeping(time: $0) }
        }

        // Stack vertically — robust on any pane size (no overflow, no clipping).
        let stack = NSStackView(views: [title, subtitle, restartBtn, closeBtn])
        if !pane.isCodex { stack.insertArrangedSubview(sleeper, at: 0) }
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 10
        stack.setCustomSpacing(4, after: title)        // tighten title→subtitle
        stack.setCustomSpacing(18, after: subtitle)    // breathe before buttons
        stack.translatesAutoresizingMaskIntoConstraints = false
        overlay.addSubview(stack)

        // Buttons match width for a clean stacked look.
        let btnWidth = restartBtn.widthAnchor.constraint(greaterThanOrEqualToConstant: 180)
        btnWidth.priority = .defaultHigh
        let closeWidth = closeBtn.widthAnchor.constraint(equalTo: restartBtn.widthAnchor)

        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: overlay.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: overlay.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: overlay.trailingAnchor, constant: -16),
            btnWidth,
            closeWidth
        ])

        pane.terminal.addSubview(overlay)
        deadOverlays[id] = overlay
    }

    private func hideDeadOverlay(forPane pane: TabPane) {
        let id = ObjectIdentifier(pane.terminal)
        guard let overlay = deadOverlays[id] else { return }
        overlay.removeFromSuperview()
        deadOverlays.removeValue(forKey: id)
        // Clear the terminal's screen so old (dead) output doesn't bleed into
        // the fresh session's render. ESC c is the full reset escape.
        pane.terminal.feed(text: "\u{001B}c")
    }

    /// Walk up the view hierarchy to the TerminalView hosting this control.
    /// The dead overlay nests controls (terminal > overlay > stack > button),
    /// so a fixed superview count is fragile — climb until we hit the terminal.
    static func enclosingTerminalView(from view: NSView) -> TerminalView? {
        var current: NSView? = view.superview
        while let v = current {
            if let t = v as? TerminalView { return t }
            current = v.superview
        }
        return nil
    }

    @objc private func restartSharedFromOverlay(_ sender: NSButton) {
        ClaudeBackend.shared.startIfNeeded()
        guard tabPanes.indices.contains(0),
              let pane = tabPanes[0].first(where: { $0.wrapper == nil }) else { return }
        hideDeadOverlay(forPane: pane)
    }

    @objc private func restartPrivateFromOverlay(_ sender: NSButton) {
        guard let terminal = Self.enclosingTerminalView(from: sender) else { return }
        for paneList in tabPanes {
            if let pane = paneList.first(where: { $0.terminal === terminal }),
               let wrapper = pane.wrapper {
                hideDeadOverlay(forPane: pane)
                wrapper.restart()
                return
            }
        }
    }

    @objc private func quitOpusFromOverlay() {
        NSApp.terminate(nil)
    }

    func updatePrivateTabTitle(_ wrapper: PrivateTerminalTab) {
        for (tabIdx, paneList) in tabPanes.enumerated() {
            guard let pane = paneList.first(where: { $0.wrapper === wrapper }) else { continue }
            pane.title = wrapper.title
            let activeIdx = tabActivePaneIndex.indices.contains(tabIdx) ? tabActivePaneIndex[tabIdx] : 0
            if paneList.indices.contains(activeIdx) && paneList[activeIdx] === pane {
                tabTitles[tabIdx] = wrapper.title
                tabStrip.titles = tabTitles
            }
            return
        }
    }

    private func terminalFrame() -> NSRect { terminalArea.bounds }

    private func styleTerminal(_ t: TerminalView) {
        (t as? OpusTerminalView)?.owner = self
        t.autoresizingMask = [.width, .height]
        t.nativeBackgroundColor = .clear
        t.nativeForegroundColor = OpusTheme.cream
        // Explicit caret color — the default can inherit the (clear) background
        // and become invisible. Cream stays readable on blur. (Was a
        // one-off warmer cream, 0.96/0.91/0.82 — unified onto the same
        // OpusTheme.cream token used everywhere else.)
        t.caretColor = OpusTheme.cream
        t.caretTextColor = OpusTheme.caretText
        t.allowMouseReporting = false
        t.font = OpusPreferences.shared.resolvedTerminalFont()
        // Scrollback applied at pane creation; existing panes keep their depth until recreated.
        t.changeScrollback(OpusPreferences.shared.scrollbackLines)
    }

    // MARK: Cockpit — broadcast input to every pane of the active tab (Lot 3, Task 7)

    /// Toggle broadcast arming (Cmd+Shift+I, wired in both hosts' key
    /// handlers). Arming is a silent no-op when the active tab has fewer
    /// than 2 panes — there's nothing to broadcast TO, and a lone pane
    /// broadcasting to itself is meaningless. No beep, no toast: the border
    /// painted by `refreshBroadcastBorders` is the only indicator, by
    /// design (keyboard-only feature, no toolbar button).
    func toggleBroadcast() {
        guard tabPanes.indices.contains(activeTabIndex) else { return }
        if !broadcastArmed && tabPanes[activeTabIndex].count < 2 { return }
        broadcastArmed.toggle()
    }

    /// Paint (armed) or clear (disarmed) the 2pt icy-cyan border on every
    /// pane of the ACTIVE tab. `wantsLayer` is already `true` on every
    /// `TerminalView` — SwiftTerm's `MacTerminalView` sets it in its own
    /// `init` — so `.layer` is guaranteed non-nil here without this
    /// container forcing it; the explicit set below is defensive insurance,
    /// not a fix for anything observed.
    private func refreshBroadcastBorders() {
        guard tabPanes.indices.contains(activeTabIndex) else { return }
        let width: CGFloat = broadcastArmed ? 2 : 0
        for pane in tabPanes[activeTabIndex] {
            pane.terminal.wantsLayer = true
            pane.terminal.layer?.borderWidth = width
            pane.terminal.layer?.borderColor = Self.broadcastBorderColor
        }
    }

    /// The single broadcast interception point — called both from this
    /// container's own `send(source:data:)` below (the shared pane's
    /// `TerminalViewDelegate`, since `TabPane.makeShared` sets `terminal.
    /// terminalDelegate = container`) and from `PrivateTerminalTab.
    /// send(source:data:)` (every private pane's own delegate) for every
    /// keystroke. Returns `true` when `broadcastArmed` and `source` belongs
    /// to the ACTIVE tab — in that case `data` has already been written to
    /// every pane of that tab via `broadcast(data:)`, which includes
    /// `source`'s own PTY in its walk, so the caller must NOT also send it
    /// again (that's exactly what the `true` return tells it: skip your
    /// normal single-target send). Returns `false` when disarmed, or when
    /// `source` isn't in the active tab (a background tab's pane isn't
    /// first responder and shouldn't be producing input today, but costs
    /// nothing to guard) — the caller proceeds with its own normal send.
    func interceptForBroadcast(source: TerminalView, data: ArraySlice<UInt8>) -> Bool {
        guard broadcastArmed, isPaneInActiveTab(source) else { return false }
        broadcast(data: data)
        return true
    }

    private func isPaneInActiveTab(_ terminal: TerminalView) -> Bool {
        guard tabPanes.indices.contains(activeTabIndex) else { return false }
        return tabPanes[activeTabIndex].contains { $0.terminal === terminal }
    }

    /// Write `data` to every pane of the ACTIVE tab: private panes via
    /// their own PTY wrapper (`sendInput`), the shared pane via
    /// `ClaudeBackend` directly. NEVER `terminal.feed()` on any of them —
    /// that would forge a duplicate echo; the PTYs already echo their own
    /// input back through the normal read loop, so feeding here on top of
    /// that would double every character on screen.
    ///
    /// Thin wrapper over the per-pane overload below, for the common case
    /// (keystroke broadcast) where every pane gets the SAME bytes.
    private func broadcast(data: ArraySlice<UInt8>) {
        broadcast { _ in data }
    }

    /// Per-pane variant (FINDING (a), v1.6 backlog task-1 fix round):
    /// `bytesForPane` is invoked once per pane of the active tab so each
    /// pane can determine its OWN delivery bytes independently — e.g.
    /// `deliverAsPaste` uses this to decide bracketed-paste wrapping from
    /// THAT pane's own `bracketedPasteMode`, not the active pane's. Keystroke
    /// broadcast (`broadcast(data:)` above) is just this with a
    /// constant-returning closure, so both share the exact same
    /// `sharedSent`-guarded fan-out — no duplicated iteration/guard logic
    /// between the two.
    ///
    /// `sharedSent` caps the shared-backend write at exactly one call even
    /// if the active tab somehow held two shared panes (it never does today
    /// — `TabPane.makeShared` is only ever called once, for tab 0 — but the
    /// guard is free insurance against a future regression that lets two
    /// slip into the same tab's pane list).
    private func broadcast(bytesForPane: (TabPane) -> ArraySlice<UInt8>) {
        guard tabPanes.indices.contains(activeTabIndex) else { return }
        var sharedSent = false
        for pane in tabPanes[activeTabIndex] {
            let data = bytesForPane(pane)
            if let wrapper = pane.wrapper {
                wrapper.sendInput(bytes: data)
            } else if !sharedSent {
                ClaudeBackend.shared.send(data: data)
                sharedSent = true
            }
        }
    }

    // MARK: TerminalViewDelegate

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        if interceptForBroadcast(source: source, data: data) { return }
        ClaudeBackend.shared.send(data: data)
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        guard newCols > 0, newRows > 0 else { return }
        ClaudeBackend.shared.setPrimarySize(cols: UInt16(newCols), rows: UInt16(newRows))
    }

    func setTerminalTitle(source: TerminalView, title: String) {
        for (tabIdx, paneList) in tabPanes.enumerated() {
            guard let pane = paneList.first(where: { $0.terminal === source }) else { continue }
            pane.title = title
            let activeIdx = tabActivePaneIndex.indices.contains(tabIdx) ? tabActivePaneIndex[tabIdx] : 0
            if paneList.indices.contains(activeIdx) && paneList[activeIdx] === pane {
                tabTitles[tabIdx] = title
                tabStrip.titles = tabTitles
            }
            return
        }
    }

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func clipboardCopy(source: TerminalView, content: Data) {
        NSPasteboard.general.clearContents()
        if let s = String(data: content, encoding: .utf8) {
            NSPasteboard.general.setString(s, forType: .string)
        }
    }
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    func bell(source: TerminalView) {
        // Report the RINGING pane's tab title, not necessarily the active
        // one — a background tab can bell too. Same lookup pattern as
        // setTerminalTitle just above.
        for (tabIdx, paneList) in tabPanes.enumerated() where paneList.contains(where: { $0.terminal === source }) {
            ClaudeAttention.shared.bellReceived(title: tabTitles.indices.contains(tabIdx) ? tabTitles[tabIdx] : "")
            return
        }
        ClaudeAttention.shared.bellReceived(title: tabTitles.indices.contains(activeTabIndex) ? tabTitles[activeTabIndex] : "")
    }
    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        if let url = URL(string: link) { NSWorkspace.shared.open(url) }
    }
}

extension TerminalContainerView {
    func focusInput() {
        if let reader { window?.makeFirstResponder(reader.prompt) }
        else if let terminal = activeTerminal { window?.makeFirstResponder(terminal) }
    }

    func readingKey(_ event: NSEvent, mods: NSEvent.ModifierFlags) -> Bool? {
        if mods == [.command, .shift], event.charactersIgnoringModifiers?.lowercased() == "r" {
            if !event.isARepeat { toggleReading() }
            return true
        }
        guard let reader else { return nil }
        if mods == [.command, .shift], ["g", "i"].contains(event.charactersIgnoringModifiers?.lowercased()) {
            toggleReading()
            return nil
        }
        if event.keyCode == 53, !reader.prompt.hasMarkedText() {
            toggleReading()
            return true
        }
        if mods == .command {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "c", "a", "x", "z": return false
            case "v":
                if artifactsDrawerHasFocus { return false }
                focusInput()
                reader.prompt.paste(nil)
                return true
            case "f", "g", "k":
                toggleReading()
                return nil
            default: break
            }
            if [125, 126].contains(event.keyCode) { return false }
        }
        return nil
    }

    private func paneActivity(_ pane: TabPane) -> PaneActivity {
        if let monitor = pane.wrapper?.codexMonitor { return monitor.activity }
        return sessionId(for: pane).map(ClaudeStateStore.shared.state(forSessionId:)) ?? .idle
    }

    private func toggleReading() {
        guard readingTabs.indices.contains(activeTabIndex) else { return }
        readingTabs[activeTabIndex] = reader == nil
        if reader == nil { restoreReading() }
        else {
            endReading()
            focusInput()
        }
    }

    private func restoreReading() {
        guard reader == nil, let pane = activePane, readingTabs.indices.contains(activeTabIndex),
              readingTabs[activeTabIndex] else { return }
        let picker = pane.wrapper?.codex == .resume(nil) && pane.wrapper?.codexMonitor?.file == nil
        guard ReadingMode.shouldRead(preferred: true, supported: pane.acceptsAttachments,
                                     activity: paneActivity(pane), picker: picker) else {
            readingTabs[activeTabIndex] = false
            return
        }
        syncAttachmentFocus()
        closeFindBarIfOpen()
        broadcastArmed = false
        pane.mediaReplies.dismiss()
        replyDrawerGeneration += 1
        stopReplyDrawerTimer()
        replyDrawer.stopMedia()
        replyDrawer.reply = nil
        let view = ReadingView(frame: .zero)
        reader = view
        readingPane = pane
        buttonBar.reading = true
        let wide = bounds.width - OpusPreferences.shared.drawerWidth(for: .reply) >= 440
        view.install(in: self, terminalArea: terminalArea, topBar: topBar, replyDrawer: replyDrawer, wide: wide)
        view.prompt.string = pane.readingDraft
        view.prompt.setSelectedRange(NSRange(location: (pane.readingDraft as NSString).length, length: 0))
        view.prompt.attach = { [weak self] input in self?.receive(input) }
        view.onSubmit = { [weak self] in self?.submitReadingPrompt() }
        view.onOlder = { [weak self] in self?.readConversation(older: true) }
        view.onPreview = replyDrawer.onPreview
        view.mini.onReturn = { [weak self] in self?.toggleReading() }
        drawerDock?.show(wide ? .reply : .none)
        focusInput()
        readingTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            self.readConversation()
        }
        readConversation()
    }

    private func endReading() {
        guard let reader else { return }
        readingTimer?.invalidate()
        readingTimer = nil
        readingFeed = nil
        readingPane?.readingDraft = reader.prompt.string
        readingPane = nil
        reader.stopMedia()
        dismissAttachmentPreview()
        reader.removeFromSuperview()
        self.reader = nil
        reader.mini.removeFromSuperview()
        buttonBar.reading = false
        drawerDock?.show(.none)
        terminalArea.autoresizesSubviews = true
        preferencesDidChange()
        for tab in tabs where tab.frame != terminalArea.bounds { tab.frame = terminalArea.bounds }
    }

    private func updateReadingStatus(activity: String? = nil) {
        guard let reader, let pane = readingPane, pane === activePane else { return }
        let state = paneActivity(pane)
        if state == .needsInput || !readingTabs[activeTabIndex] {
            toggleReading()
            if state != .needsInput, let waiting = tabPanes[activeTabIndex].first(where: { paneActivity($0) == .needsInput }) {
                window?.makeFirstResponder(waiting.terminal)
                syncAttachmentFocus()
            }
            return
        }
        reader.status(working: state == .working, activity: pane.lastTool ?? activity ?? readingFeed?.activity,
                      inserted: pane.insertedInTerminal)
    }

    private func readConversation(older: Bool = false) {
        guard let reader, let pane = readingPane, let window, window.isVisible,
              window.occlusionState.contains(.visible), activePane === pane else { return }
        let screen = pane.terminal.terminalContentSnapshot(region: .history(maximumScrollbackRows: 0))
        if ReadingMode.needsTerminal(screen) {
            toggleReading()
            return
        }
        if drawerDock?.occupant == .reply, let screen { reader.mini.capture(screen) }
        updateReadingStatus()
        guard self.reader === reader else { return }
        let codex = pane.isCodex
        let candidates: [URL]
        if codex, let file = pane.wrapper?.codexMonitor?.file {
            candidates = [file]
        } else if let id = sessionId(for: pane) {
            let reported = ClaudeStateStore.shared.transcriptPath(forPaneToken: ObjectIdentifier(pane.terminal))
            candidates = reported.map { [URL(fileURLWithPath: $0)] }
                ?? Self.transcriptCandidates(sessionId: id, cwd: pane.launchDirectory)
        } else { return }
        if readingFeed?.candidates != candidates {
            reader.display([], codex: codex, hasOlder: false)
            readingFeed = ReadingFeed(candidates: candidates, codex: codex, directory: pane.launchDirectory)
        }
        readingFeed?.update(working: paneActivity(pane) == .working, older: older) { [weak self, weak reader] history in
            guard let self, let reader, self.reader === reader else { return }
            reader.display(history.turns, codex: codex, hasOlder: history.hasOlder)
            self.updateReadingStatus(activity: history.activity)
        }
    }

    private func submitReadingPrompt() {
        guard let pane = readingPane, let reader, activePane === pane, pane.shellPid > 0 else { NSSound.beep(); return }
        guard paneActivity(pane) != .needsInput, !ReadingMode.needsTerminal(pane.terminal) else { toggleReading(); return }
        if !pane.attachments.entries.isEmpty { insertAttachments(); return }
        let text = reader.prompt.string
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || pane.insertedInTerminal else { return }
        let pid = pane.shellPid
        let session = pane.wrapper?.sessionId
        reader.prompt.string = ""
        reader.prompt.undoManager?.removeAllActions()
        pane.insertedInTerminal = false
        if ReadingMode.isCommand(text) { toggleReading() }
        Self.submitPrompt(text, bracketed: true) { [weak self, weak pane] bytes in
            guard let self, let pane, pane.shellPid == pid, pane.wrapper?.sessionId == session else { return }
            if bytes.count == 1, self.paneActivity(pane) == .needsInput || ReadingMode.needsTerminal(pane.terminal) {
                if self.readingPane === pane { self.toggleReading() }
                return
            }
            if let wrapper = pane.wrapper { wrapper.sendInput(bytes: bytes) }
            else { ClaudeBackend.shared.send(data: bytes) }
        }
    }
}
