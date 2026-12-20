import AppKit
import SwiftTerm

final class ReadingPrompt: NSTextView {
    var submit: (() -> Void)?
    var attach: ((AttachmentInput) -> Void)?

    private let edits = UndoManager()
    override var undoManager: UndoManager? { edits }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if string.isEmpty {
            ("Écrire un message…" as NSString).draw(at: NSPoint(x: 6, y: 0),
                withAttributes: [.font: font ?? NSFont.systemFont(ofSize: 14), .foregroundColor: OpusTheme.cream(0.5)])
        }
    }

    override func keyDown(with event: NSEvent) {
        if [36, 76].contains(event.keyCode), !hasMarkedText() {
            if event.modifierFlags.contains(.shift) { insertNewlineIgnoringFieldEditor(nil) }
            else if !event.isARepeat { submit?() }
            return
        }
        super.keyDown(with: event)
    }

    override func paste(_ sender: Any?) {
        guard let input = AttachmentInput.read(.general) else { super.paste(sender); return }
        if case .text(let text) = input { insertText(text, replacementRange: selectedRange()) }
        else { attach?(input) }
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let input = AttachmentInput.read(sender.draggingPasteboard) else { return super.performDragOperation(sender) }
        if case .text = input { return super.performDragOperation(sender) }
        attach?(input)
        return true
    }
}

final class ReadingScrollView: NSScrollView {
    var onScroll: (() -> Void)?

    override func scrollWheel(with event: NSEvent) {
        super.scrollWheel(with: event)
        if event.scrollingDeltaY != 0 { onScroll?() }
    }
}

final class ConversationStack: NSStackView {
    var onLayout: (() -> Void)?

    override func layout() {
        super.layout()
        onLayout?()
    }
}

class ConversationView: NSView {
    let scroll = ReadingScrollView()
    private let document = FlippedView()
    let stack = ConversationStack()
    private let empty = NSTextField(labelWithString: "La conversation apparaîtra ici")
    private var displayed: [(id: UInt64, revision: UUID, view: NSStackView)] = []
    private var following = true
    private var targetAnswer: UInt64?
    private var updating = false
    private var hasOlder = false
    private var hasNewer = false
    private var anchor: (id: UInt64, inset: CGFloat)?
    private let loading = NSTextField(labelWithString: "Chargement…")
    private var paging = false
    var onPage: ((ReadingHistory.Request) -> Void)?
    var refreshRequest: ReadingHistory.Request { following ? .latest : .stay }
    var onPreview: ((URL) -> Void)?
    var cards: [ReplyMediaView] {
        displayed.flatMap { $0.view.arrangedSubviews.compactMap { $0 as? ReplyMediaView } }
    }

    private(set) var feed: ReadingFeed?
    private var firstRevision: UUID? { displayed.first?.revision }
    private var lastRevision: UUID? { displayed.last?.revision }
    var onDismiss: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = document
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 28
        document.addSubview(stack)
        document.translatesAutoresizingMaskIntoConstraints = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        empty.textColor = OpusTheme.cream(0.52)
        loading.textColor = OpusTheme.cream(0.55)
        loading.font = .systemFont(ofSize: 11)
        loading.isHidden = true
        for view in [scroll, empty, loading] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        let clip = scroll.contentView
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            document.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            document.topAnchor.constraint(equalTo: clip.topAnchor),
            document.widthAnchor.constraint(equalTo: clip.widthAnchor),
            stack.centerXAnchor.constraint(equalTo: document.centerXAnchor),
            stack.topAnchor.constraint(equalTo: document.topAnchor, constant: 24),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -20),
            loading.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            loading.topAnchor.constraint(equalTo: scroll.topAnchor, constant: 5),
            empty.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
        ])
        scroll.onScroll = { [weak self] in self?.scrolled() }
        // The document's frame notification can precede the new row positions.
        stack.onLayout = { [weak self] in self?.resized() }
        document.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(resized), name: NSView.frameDidChangeNotification, object: document)
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSScrollView.didLiveScrollNotification, object: scroll)
    }

    required init?(coder: NSCoder) { fatalError() }

    func followLatest() {
        following = true
        anchor = nil
        paging = false
        loading.isHidden = true
        targetAnswer = nil
        layoutSubtreeIfNeeded()
        document.scroll(NSPoint(x: 0, y: bottom))
    }

    func reveal(_ id: UInt64) {
        guard following else { return }
        targetAnswer = id
        resized()
    }

    func reset() {
        stopMedia()
        feed = nil
        targetAnswer = nil
        display([], codex: false, hasOlder: false)
    }

    func attach(_ source: ReadingFeed) {
        guard feed !== source || lastRevision != source.history.turns.last?.revision
                || firstRevision != source.history.turns.first?.revision else { return }
        if let feed, feed !== source { reset() }
        feed = source
        if following && source.history.hasNewer { return }
        present(source.history)
    }

    func present(_ history: ReadingHistory) {
        display(history.turns, codex: history.codex, hasOlder: history.hasOlder, hasNewer: history.hasNewer)
    }

    func stopMedia() {
        cards.forEach { $0.stop() }
        onDismiss?()
    }

    private var bottom: CGFloat { max(0, document.frame.height - scroll.contentView.bounds.height) }

    @objc private func resized() {
        guard !updating else { return }
        if !following {
            if let anchor, let row = displayed.first(where: { $0.id == anchor.id })?.view {
                let top = row.convert(row.bounds, to: document).minY
                document.scroll(NSPoint(x: 0, y: top + anchor.inset))
            }
            return
        }
        var y = bottom
        if let targetAnswer, let row = displayed.first(where: { $0.id == targetAnswer })?.view {
            let end = row.convert(row.bounds, to: document).maxY
            y = max(0, end + 20 - scroll.contentView.bounds.height)
        }
        document.scroll(NSPoint(x: 0, y: y))
    }

    @objc private func scrolled() {
        guard !updating else { return }
        let y = scroll.contentView.bounds.minY
        targetAnswer = nil
        let nearTop = hasOlder && y < 48
        following = !nearTop && !hasNewer && bottom - y < 24
        anchor = nil
        if following {
            if displayed.count > ReadingHistory.pageSize || paging {
                loading.isHidden = true
                paging = false
                onPage?(.latest)
            }
            return
        }
        // A thumbnail can change height after the page has been inserted.
        // Keep the offset inside the visible turn until the next user scroll.
        if let item = displayed.first(where: { $0.view.convert($0.view.bounds, to: document).maxY > y }) {
            anchor = (item.id, y - item.view.convert(item.view.bounds, to: document).minY)
        }
        guard !paging, let onPage else { return }
        if nearTop {
            paging = true
            loading.isHidden = false
            onPage(.older)
        } else if hasNewer && bottom - y < 48 {
            paging = true
            onPage(.newer)
        }
    }

    func display(_ turns: [ReadingTurn], codex: Bool, hasOlder: Bool, hasNewer: Bool = false) {
        paging = false
        loading.isHidden = true
        self.hasNewer = hasNewer
        self.hasOlder = hasOlder
        guard displayed.count != turns.count || zip(displayed, turns).contains(where: {
            $0.id != $1.id || $0.revision != $1.revision
        }) else { return }
        if let targetAnswer, turns.last(where: { $0.answer != nil })?.id != targetAnswer {
            self.targetAnswer = nil
        }
        updating = true
        if displayed.isEmpty || turns.isEmpty {
            following = true
            anchor = nil
        }
        let previous = Dictionary(uniqueKeysWithValues: displayed.map { ($0.id, $0) })
        let kept = Dictionary(uniqueKeysWithValues: turns.map { ($0.id, $0.revision) })
        for item in displayed where kept[item.id] != item.revision {
            for case let card as ReplyMediaView in item.view.arrangedSubviews {
                card.loading?.cancel()
                card.stop()
            }
            item.view.removeFromSuperview()
        }
        empty.isHidden = !turns.isEmpty
        displayed = turns.enumerated().map { index, turn in
            if let item = previous[turn.id], item.revision == turn.revision { return item }
            let row = turnView(turn, codex: codex)
            stack.insertArrangedSubview(row, at: index)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            return (turn.id, turn.revision, row)
        }
        layoutSubtreeIfNeeded()
        updating = false
        resized()
    }

    private func turnView(_ turn: ReadingTurn, codex: Bool) -> NSStackView {
        let row = NSStackView()
        row.orientation = .vertical
        row.alignment = .leading
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        let bubble = NSView()
        bubble.wantsLayer = true
        bubble.layer?.cornerRadius = 12
        bubble.layer?.backgroundColor = OpusTheme.cyan.withAlphaComponent(0.11).cgColor
        let question = NSTextField(wrappingLabelWithString: turn.prompt.isEmpty ? "Pièce jointe" : turn.prompt)
        question.isSelectable = true
        question.font = .systemFont(ofSize: 14)
        question.textColor = OpusTheme.cream
        if turn.notice {
            bubble.layer?.backgroundColor = NSColor.clear.cgColor
            question.font = .systemFont(ofSize: 12)
            question.textColor = OpusTheme.cream(0.5)
        }
        question.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let lane = NSView()
        lane.addSubview(bubble)
        bubble.addSubview(question)
        row.addArrangedSubview(lane)
        lane.isHidden = turn.id == ReadingTurn.previewID
        let header = NSStackView()
        header.spacing = 8
        let avatar = NSImageView()
        avatar.image = NSImage(size: NSSize(width: 24, height: 24), flipped: false) { rect in
            if codex { CodexAvatar.draw(.init(activity: .idle), in: rect) }
            else { ClaudeAvatar.draw(ClaudeAvatar.lookingAround(time: 0), color: OpusTheme.amber, in: rect) }
            return true
        }
        let author = NSTextField(labelWithString: codex ? "Codex" : "Claude")
        author.font = .systemFont(ofSize: 13, weight: .semibold)
        author.textColor = OpusTheme.cream
        let actions = NSTextField(labelWithString: turn.actions > 0 ? "\(turn.actions) action" + (turn.actions == 1 ? "" : "s") : "")
        actions.font = .systemFont(ofSize: 11)
        actions.textColor = OpusTheme.cream(0.5)
        let copy = CopyButton(title: "Tout copier")
        copy.isHidden = turn.answer == nil
        // Copying the terminal's hard wraps or a preview's caption would lose the original prose and paths.
        copy.onCopy = { turn.answer?.blocks ?? [] }
        let space = NSView()
        for view in [avatar, author, actions, space, copy] { header.addArrangedSubview(view) }
        row.addArrangedSubview(header)
        for view in [lane, bubble, question, header] { view.translatesAutoresizingMaskIntoConstraints = false }
        NSLayoutConstraint.activate([
            header.widthAnchor.constraint(equalTo: row.widthAnchor),
            lane.widthAnchor.constraint(equalTo: row.widthAnchor),
            bubble.topAnchor.constraint(equalTo: lane.topAnchor),
            bubble.bottomAnchor.constraint(equalTo: lane.bottomAnchor),
            bubble.trailingAnchor.constraint(equalTo: lane.trailingAnchor),
            bubble.widthAnchor.constraint(lessThanOrEqualTo: lane.widthAnchor, multiplier: 0.9),
            question.leadingAnchor.constraint(equalTo: bubble.leadingAnchor, constant: 14),
            question.trailingAnchor.constraint(equalTo: bubble.trailingAnchor, constant: -14),
            question.topAnchor.constraint(equalTo: bubble.topAnchor, constant: 10),
            question.bottomAnchor.constraint(equalTo: bubble.bottomAnchor, constant: -10)
        ])
        turn.answer?.populate(row, inset: 0, preview: onPreview, stop: { [weak self] in self?.stopMedia() })
        return row
    }
}

final class ReadingView: ConversationView {
    let prompt = ReadingPrompt(frame: .zero)
    private let footer = NSTextField(labelWithString: "")
    private let send = NSButton()
    var onSubmit: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        footer.font = .systemFont(ofSize: 12, weight: .medium)
        footer.textColor = OpusTheme.cyan
        footer.lineBreakMode = .byTruncatingTail
        footer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let field = NSView()
        field.wantsLayer = true
        field.layer?.cornerRadius = 13
        field.layer?.backgroundColor = OpusTheme.fieldBackground.cgColor
        field.layer?.borderWidth = 1
        field.layer?.borderColor = OpusTheme.cream(0.13).cgColor
        let input = NSScrollView()
        input.drawsBackground = false
        input.hasVerticalScroller = true
        input.autohidesScrollers = true
        prompt.isRichText = false
        prompt.allowsUndo = true
        prompt.isAutomaticQuoteSubstitutionEnabled = false
        prompt.isAutomaticDashSubstitutionEnabled = false
        prompt.isAutomaticSpellingCorrectionEnabled = false
        prompt.drawsBackground = false
        prompt.isVerticallyResizable = true
        prompt.isHorizontallyResizable = false
        prompt.autoresizingMask = .width
        prompt.textContainer?.widthTracksTextView = true
        prompt.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        prompt.font = .systemFont(ofSize: 14)
        prompt.textColor = OpusTheme.cream
        prompt.insertionPointColor = OpusTheme.cyan
        prompt.setAccessibilityLabel("Message")
        prompt.submit = { [weak self] in self?.onSubmit?() }
        input.documentView = prompt
        send.isBordered = false
        send.title = ""
        send.image = NSImage(systemSymbolName: "arrow.up.circle.fill", accessibilityDescription: "Envoyer")?
            .withSymbolConfiguration(.init(pointSize: 26, weight: .medium))
        send.contentTintColor = OpusTheme.cyan
        send.target = self
        send.action = #selector(submit)
        for view in [field, footer] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        for view in [input, send] {
            view.translatesAutoresizingMaskIntoConstraints = false
            field.addSubview(view)
        }
        let ideal = field.widthAnchor.constraint(equalToConstant: 720)
        ideal.priority = .init(490)
        NSLayoutConstraint.activate([
            scroll.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -5),
            stack.widthAnchor.constraint(equalTo: field.widthAnchor),
            footer.leadingAnchor.constraint(equalTo: field.leadingAnchor, constant: 4),
            footer.trailingAnchor.constraint(equalTo: field.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: field.topAnchor, constant: -8),
            field.centerXAnchor.constraint(equalTo: centerXAnchor),
            field.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -40), ideal,
            field.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -16),
            field.heightAnchor.constraint(equalToConstant: 68),
            input.leadingAnchor.constraint(equalTo: field.leadingAnchor, constant: 10),
            input.topAnchor.constraint(equalTo: field.topAnchor, constant: 12),
            input.bottomAnchor.constraint(equalTo: field.bottomAnchor, constant: -10),
            input.trailingAnchor.constraint(equalTo: send.leadingAnchor, constant: -6),
            send.widthAnchor.constraint(equalToConstant: 36),
            send.trailingAnchor.constraint(equalTo: field.trailingAnchor, constant: -10),
            send.centerYAnchor.constraint(equalTo: field.centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func install(in container: NSView, terminalArea: NSView, topBar: NSView) {
        // A shelf or window resize must not make a covered TUI reprint scrollback.
        terminalArea.autoresizesSubviews = false
        // Transparent like the terminal, which stays laid out underneath at its size.
        terminalArea.alphaValue = 0
        self.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(self, positioned: .above, relativeTo: terminalArea)
        NSLayoutConstraint.activate([
            self.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            self.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            self.topAnchor.constraint(equalTo: topBar.bottomAnchor),
            self.bottomAnchor.constraint(equalTo: terminalArea.bottomAnchor)
        ])
    }

    @objc private func submit() { onSubmit?() }

    func status(working: Bool, activity: String?, inserted: Bool) {
        if working {
            footer.stringValue = "●   En cours" + (activity.map { "   ·   \($0)" } ?? "")
        } else {
            footer.stringValue = inserted ? "Pièces jointes insérées   ·   Entrée pour envoyer" : ""
        }
    }

}

