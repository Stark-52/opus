import AppKit

final class MenuBarAvatar {
    static let shared = MenuBarAvatar()
    /// The image's side; the avatar takes 0.78 of it so a hop is never cut.
    private static let size: CGFloat = 22

    private struct Report {
        weak var source: AnyObject?
        var states: [PaneActivity]
        var focus: (Int) -> Void
        var titles: [String] = []
        var codex: [Bool] = []
        func isCodex(_ index: Int) -> Bool { codex.indices.contains(index) && codex[index] }
        /// What Claude does in a tab and for how long, read when the menu opens.
        var describe: (Int) -> String? = { _ in nil }
    }

    private var item: NSStatusItem?
    private var reports: [Report] = []
    private(set) var showsCodex = false
    private(set) var activity: PaneActivity = .idle
    /// The week's usage in percent, for heavy lids and the tooltip.
    private var weekPercent: Double?
    /// How many tabs wait for an answer; from two up, the count shows.
    private var waiting = 0
    /// Turns finished today (counted when the strongest state goes from
    /// working to done); every tenth celebration gets heart eyes.
    private var finished: (day: Int, count: Int) = (0, 0)
    private var heartsThisTime = false
    private var appearanceWatch: NSKeyValueObservation?
    private var lightBar: Bool?

    static func hearts(afterFinishing count: Int) -> Bool {
        count > 0 && count % 10 == 0
    }
    private var celebrationStart: Double?
    private var timer: Timer?
    private let clickTarget = ClickTarget()
    /// Brings Opus forward without hiding it, before a tab is focused.
    private var reveal: () -> Void = {}

    /// Whether the avatar sits in the menu bar; Cmd-drag can clear it too.
    var isShown: Bool {
        get { item?.isVisible ?? false }
        set {
            item?.isVisible = newValue
            render()
            updateTimer()
        }
    }

    /// The image the menu bar shows right now, for the preview's snapshots.
    var currentImage: NSImage? { item?.button?.image }
    /// The whole button, count included, for the preview's snapshots.
    var currentButton: NSView? { item?.button }

    /// Read once per change of the setting, not on every frame.
    private var reduceMotion = !ClaudeAvatar.motionAllowed
    private var now: Double { ProcessInfo.processInfo.systemUptime }

    /// A click shows the tab that waits for you, else the one that just
    /// finished; with neither it calls `onClick` (show or hide Opus).
    /// `autosave` off keeps the item's position and visibility out of the
    /// defaults Opus shares, for a preview beside a running Opus.
    func install(onClick: @escaping () -> Void, reveal: @escaping () -> Void, autosave: Bool = true) {
        guard item == nil else { return }
        self.reveal = reveal
        // Variable: the count of waiting sessions sits beside the avatar.
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.imagePosition = .imageLeading
        item.button?.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        if autosave { item.autosaveName = "OpusClaudeAvatar" }
        item.behavior = .removalAllowed
        clickTarget.action = { [weak self] in
            // Right click (or Control click): the list of tabs.
            if let event = NSApp.currentEvent,
               event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
                self?.refresh()
                self?.showTabsMenu()
                return
            }
            self?.refresh()
            // Boop: a click makes it spin, whatever it does next.
            if let self, !self.reduceMotion {
                self.celebrationStart = self.now
                self.heartsThisTime = false
                self.render()
                self.updateTimer()
            }
            guard let self, let (report, index) = self.tabToShow() else { return onClick() }
            self.reveal()
            report.focus(index)
        }
        item.button?.target = clickTarget
        item.button?.action = #selector(ClickTarget.fire)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        self.item = item
        // A light or dark menu bar changes the soft edge: redraw on the switch.
        // Setting the image fires this observation too, so redraw only on a
        // real switch: redrawing on every notification looped forever and
        // kept the main thread busy.
        appearanceWatch = item.button?.observe(\.effectiveAppearance) { [weak self] button, _ in
            let light = Self.isLight(button.effectiveAppearance)
            DispatchQueue.main.async {
                guard let self, self.lightBar != light else { return }
                self.render()
            }
        }
        // Hello: one spin at launch.
        if !reduceMotion { celebrationStart = now }
        render()
        updateTimer()
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.motionChanged() }
        NotificationCenter.default.addObserver(forName: .opusAvatarMotionChanged, object: nil, queue: .main) { [weak self] _ in
            self?.motionChanged()
        }
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.render()
                self?.updateTimer()
            }
        }
    }

    private func motionChanged() {
        reduceMotion = !ClaudeAvatar.motionAllowed
        if reduceMotion { celebrationStart = nil }
        render()
        updateTimer()
    }

    private func tabToShow() -> (Report, Int)? {
        for wanted in [PaneActivity.needsInput, .done] {
            for report in reports where report.source != nil {
                if let index = report.states.indices.first(where: {
                    report.states[$0] == wanted && (wanted != activity || report.isCodex($0) == showsCodex)
                }) { return (report, index) }
            }
        }
        return nil
    }

    /// One line per tab: its title, then what Claude does there when it does
    /// something ("Avatar · Claude t'attend depuis 4 min").
    static func menuLine(title: String, state: String?) -> String {
        let name = title.isEmpty ? "Claude" : title
        guard let state else { return name }
        return "\(name) · \(state)"
    }

    /// Kept while the menu is open: menu items hold their targets weakly.
    private var menuTargets: [ClickTarget] = []

    private func showTabsMenu() {
        guard let button = item?.button else { return }
        let menu = NSMenu()
        menuTargets = []
        let lightBar = button.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua
        for report in reports where report.source != nil {
            for (index, state) in report.states.enumerated() {
                let title = report.titles.indices.contains(index) ? report.titles[index] : ""
                let line = Self.menuLine(title: title.isEmpty && report.isCodex(index) ? "Codex" : title,
                                         state: report.describe(index))
                let entry = NSMenuItem(title: line, action: #selector(ClickTarget.fire), keyEquivalent: "")
                if report.isCodex(index) {
                    entry.image = CodexAvatar.image(CodexAvatar.pose(state, time: 0), size: 18)
                } else {
                    let pose = state == .idle ? ClaudeAvatar.Pose(eyes: .closed, asleep: true)
                        : (ClaudeAvatar.pose(state, time: 0.3) ?? ClaudeAvatar.Pose())
                    entry.image = ClaudeAvatar.image(pose, color: OpusTheme.activityColor(state) ?? OpusTheme.cream(0.5),
                                                     size: 18, shadow: lightBar)
                }
                let target = ClickTarget()
                target.action = { [weak self] in
                    self?.reveal()
                    report.focus(index)
                }
                entry.target = target
                menuTargets.append(target)
                menu.addItem(entry)
            }
        }
        if menu.items.isEmpty {
            menu.addItem(NSMenuItem(title: "Aucun onglet", action: nil, keyEquivalent: ""))
        }
        menu.addItem(.separator())
        let animate = NSMenuItem(title: "Animer les avatars", action: #selector(ClickTarget.fire), keyEquivalent: "")
        animate.state = OpusPreferences.shared.avatarAnimated ? .on : .off
        let toggle = ClickTarget()
        toggle.action = { OpusPreferences.shared.avatarAnimated.toggle() }
        animate.target = toggle
        menuTargets.append(toggle)
        menu.addItem(animate)
        let open = NSMenuItem(title: "Afficher Opus", action: #selector(ClickTarget.fire), keyEquivalent: "")
        let show = ClickTarget()
        show.action = { [weak self] in self?.reveal() }
        open.target = show
        menuTargets.append(show)
        menu.addItem(open)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
    }

    /// `source`'s tabs, one state each, and how to bring one of them up;
    /// a source that goes away stops counting.
    func report(_ states: [PaneActivity], from source: AnyObject, titles: [String] = [], codex: [Bool] = [],
                describe: @escaping (Int) -> String? = { _ in nil }, focus: @escaping (Int) -> Void) {
        reports.removeAll { $0.source === source }
        reports.append(Report(source: source, states: states, focus: focus, titles: titles, codex: codex, describe: describe))
        refresh()
    }

    /// The latest usage windows; only the week's matters here.
    func reportUsage(_ windows: [UsageWindow]) {
        let week = windows.first { $0.kind == .sevenDay }?.percent
        guard week != weekPercent else { return }
        // A fresh week deserves a party.
        if ClaudeAvatar.weekReset(from: weekPercent, to: week), !reduceMotion {
            celebrationStart = now
            heartsThisTime = false
        }
        weekPercent = week
        render()
        updateTimer()
    }

    static func winner(_ tabs: [(PaneActivity, Bool)]) -> (activity: PaneActivity, codex: Bool) {
        let strongest = ClaudeAvatar.strongest(tabs.map { $0.0 })
        // A tie must not swap the character on every background refresh.
        return (strongest, !tabs.isEmpty && !tabs.contains { $0.0 == strongest && !$0.1 })
    }

    private func refresh() {
        reports.removeAll { $0.source == nil }
        let all = reports.flatMap { report in report.states.indices.map { (report.states[$0], report.isCodex($0)) } }
        let (next, codex) = Self.winner(all)
        let waitingNow = all.filter { $0.0 == .needsInput }.count
        if waitingNow != waiting {
            waiting = waitingNow
            render()
        }
        guard next != activity || showsCodex != codex else { return }
        showsCodex = codex
        if activity == .working, next == .done {
            let day = Calendar.current.ordinality(of: .day, in: .era, for: Date()) ?? 0
            finished = finished.day == day ? (day, finished.count + 1) : (day, 1)
            heartsThisTime = Self.hearts(afterFinishing: finished.count)
            if !reduceMotion { celebrationStart = now }
        }
        if next != .done { celebrationStart = nil }
        activity = next
        render()
        updateTimer()
        DockAvatar.shared.follow()
    }

    /// Every new image makes AppKit redraw the item once per menu bar, which
    /// took about 40% of the main thread at 12 frames a second. With Opus in
    /// front the tab strip already shows the state, so only a short
    /// celebration moves there.
    static func animates(visible: Bool, celebrating: Bool, animatedState: Bool, inFront: Bool) -> Bool {
        visible && (celebrating || (animatedState && !inFront))
    }

    static let framesPerSecond: Double = 6

    private func updateTimer() {
        let moving = Self.animates(visible: item?.isVisible == true, celebrating: celebrationStart != nil,
                                   animatedState: ClaudeAvatar.isAnimated(activity, reduceMotion: reduceMotion),
                                   inFront: NSApp?.isActive == true)
        guard moving != (timer != nil) else { return }
        timer?.invalidate()
        timer = nil
        guard moving else { return }
        let timer = Timer(timeInterval: 1.0 / Self.framesPerSecond, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.refresh()
            // Cmd-drag can hide the item behind our back: stop drawing for nobody.
            guard self.item?.isVisible == true else { return self.updateTimer() }
            self.render()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    static func isLight(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua
    }

    private func render() {
        guard let button = item?.button else { return }
        lightBar = Self.isLight(button.effectiveAppearance)
        if let start = celebrationStart, ClaudeAvatar.celebrating(elapsed: now - start) == nil {
            celebrationStart = nil
            heartsThisTime = false
            updateTimer()
        }
        let celebration = celebrationStart.flatMap { ClaudeAvatar.celebrating(elapsed: now - $0) }
        if showsCodex {
            button.image = CodexAvatar.image(CodexAvatar.pose(activity, time: now, reduceMotion: reduceMotion), size: Self.size)
        } else if let color = OpusTheme.activityColor(activity),
           let pose = celebration ?? ClaudeAvatar.pose(activity, time: now, reduceMotion: reduceMotion) {
            var shown = ClaudeAvatar.tired(pose, weekPercent: weekPercent)
            if celebration != nil, heartsThisTime { shown.eyes = .hearts }
            if !reduceMotion {
                shown = ClaudeAvatar.lateNight(shown, hour: Calendar.current.component(.hour, from: Date()), time: now)
            }
            button.image = ClaudeAvatar.image(shown, color: color, size: Self.size, shadow: Self.isLight(button.effectiveAppearance))
        } else {
            let pose = ClaudeAvatar.tired(celebration ?? ClaudeAvatar.Pose(), weekPercent: weekPercent)
            let image = ClaudeAvatar.image(pose, color: .black, size: Self.size, knockout: true)
            image.isTemplate = true
            button.image = image
        }
        // Only the image changes from frame to frame: title and tooltip are
        // set when they change, so the status item is not laid out again.
        let badge = Self.badge(waiting)
        if button.title != badge { button.title = badge }
        let today = Calendar.current.ordinality(of: .day, in: .era, for: Date()) ?? 0
        let tip = Self.toolTip(activity, weekPercent: showsCodex ? nil : weekPercent, waiting: waiting,
                               finished: finished.day == today ? finished.count : 0, codex: showsCodex)
        if button.toolTip != tip {
            button.toolTip = tip
            button.setAccessibilityLabel(tip)
        }
    }

    /// The count beside the avatar: empty for none or one.
    static func badge(_ waiting: Int) -> String {
        waiting >= 2 ? "\(waiting)" : ""
    }

    static func toolTip(_ activity: PaneActivity, weekPercent: Double? = nil, waiting: Int = 0, finished: Int = 0, codex: Bool = false) -> String {
        let base = stateToolTip(activity, weekPercent: codex ? nil : weekPercent, waiting: waiting, name: codex ? "Codex" : "Claude")
        guard finished > 0 else { return base }
        return base + "\n" + (finished == 1 ? "1 tâche finie aujourd'hui" : "\(finished) tâches finies aujourd'hui")
    }

    private static func stateToolTip(_ activity: PaneActivity, weekPercent: Double?, waiting: Int, name: String) -> String {
        let state: String
        switch activity {
        case .idle: state = "\(name) se repose"
        case .working: state = "\(name) travaille"
        case .needsInput: state = waiting >= 2 ? "\(waiting) sessions t'attendent" : "\(name) attend ta réponse"
        case .done: state = "\(name) a fini"
        }
        guard let weekPercent else { return state }
        let week = "semaine \(Int(weekPercent.rounded()))\u{00A0}%"
        return state + "\n" + (weekPercent >= 100 ? week + ", limite atteinte" : week)
    }
}

private final class ClickTarget: NSObject {
    var action: (() -> Void)?
    @objc func fire() { action?() }
}
