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

class ConversationView: NSView {
    let scroll = ReadingScrollView()
    private let document = FlippedView()
    let stack = NSStackView()
    private let empty = NSTextField(labelWithString: "La conversation apparaîtra ici")
    private var displayed: [(id: UInt64, revision: UUID, view: NSStackView)] = []
    private var following = true
    private var targetAnswer: UInt64?
    private var updating = false
    private var hasOlder = false
    var onOlder: (() -> Void)?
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
        for view in [scroll, empty] {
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
            empty.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
        ])
        scroll.onScroll = { [weak self] in self?.scrolled() }
        document.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(resized), name: NSView.frameDidChangeNotification, object: document)
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSScrollView.didLiveScrollNotification, object: scroll)
    }

    required init?(coder: NSCoder) { fatalError() }

    func followLatest() {
        following = true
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
        present(source.history)
    }

    func present(_ history: ReadingHistory) {
        display(history.turns, codex: history.codex, hasOlder: history.hasOlder)
    }

    func stopMedia() {
        cards.forEach { $0.stop() }
        onDismiss?()
    }

    private var bottom: CGFloat { max(0, document.frame.height - scroll.contentView.bounds.height) }

    @objc private func resized() {
        guard !updating, following else { return }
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
        following = bottom - y < 24
        if hasOlder && y < 48 {
            hasOlder = false
            onOlder?()
        }
    }

    func display(_ turns: [ReadingTurn], codex: Bool, hasOlder: Bool) {
        self.hasOlder = hasOlder
        guard displayed.count != turns.count || zip(displayed, turns).contains(where: {
            $0.id != $1.id || $0.revision != $1.revision
        }) else { return }
        if let targetAnswer, turns.last(where: { $0.answer != nil })?.id != targetAnswer {
            self.targetAnswer = nil
        }
        updating = true
        let y = scroll.contentView.bounds.minY
        let anchor = displayed.first?.view
        let originalTop = anchor?.convert(NSPoint.zero, to: document).y ?? 0
        if displayed.isEmpty || turns.isEmpty { following = true }
        let previous = Dictionary(uniqueKeysWithValues: displayed.map { ($0.id, $0) })
        let kept = Set(turns.map(\.id))
        for item in displayed where !kept.contains(item.id) { item.view.removeFromSuperview() }
        empty.isHidden = !turns.isEmpty
        displayed = turns.enumerated().map { index, turn in
            if let item = previous[turn.id], item.revision == turn.revision { return item }
            previous[turn.id]?.view.removeFromSuperview()
            let row = turnView(turn, codex: codex)
            stack.insertArrangedSubview(row, at: index)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            return (turn.id, turn.revision, row)
        }
        layoutSubtreeIfNeeded()
        updating = false
        var target = y
        if let anchor, anchor.superview != nil, anchor !== displayed.first?.view, displayed.last?.id != ReadingTurn.previewID {
            following = false
            target += anchor.convert(NSPoint.zero, to: document).y - originalTop
        }
        if following { resized() }
        else { document.scroll(NSPoint(x: 0, y: target)) }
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
    let mini = TerminalMiniature(frame: .zero)
    let prompt = ReadingPrompt(frame: .zero)
    private let footer = NSTextField(labelWithString: "")
    private let send = NSButton()
    var onSubmit: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor(calibratedWhite: 0.105, alpha: 1).cgColor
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

    func install(in container: NSView, terminalArea: NSView, topBar: NSView, replyDrawer: ReplyDrawerView, wide: Bool) {
        // A shelf or window resize must not make a covered TUI reprint scrollback.
        terminalArea.autoresizesSubviews = false
        self.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(self, positioned: .above, relativeTo: terminalArea)
        mini.translatesAutoresizingMaskIntoConstraints = false
        replyDrawer.addSubview(mini)
        let left = self.leadingAnchor.constraint(equalTo: wide ? replyDrawer.trailingAnchor : container.leadingAnchor)
        left.priority = .init(495)
        let minimum = self.widthAnchor.constraint(greaterThanOrEqualToConstant: 320)
        minimum.priority = .init(499)
        NSLayoutConstraint.activate([
            left, minimum, self.leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor),
            self.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            self.topAnchor.constraint(equalTo: topBar.bottomAnchor),
            self.bottomAnchor.constraint(equalTo: terminalArea.bottomAnchor),
            mini.leadingAnchor.constraint(equalTo: replyDrawer.leadingAnchor),
            mini.trailingAnchor.constraint(equalTo: replyDrawer.trailingAnchor),
            mini.topAnchor.constraint(equalTo: replyDrawer.topAnchor),
            mini.bottomAnchor.constraint(equalTo: replyDrawer.bottomAnchor)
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

final class TerminalMiniature: NSView {
    private let preview = NSImageView()
    var onReturn: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor(calibratedWhite: 0.075, alpha: 1).cgColor
        let title = NSTextField(labelWithString: "Terminal")
        title.textColor = OpusTheme.cream
        title.font = .systemFont(ofSize: 13, weight: .medium)
        let hint = NSTextField(labelWithString: "Esc   ·   Retour au terminal")
        hint.textColor = OpusTheme.cream(0.6)
        hint.font = .systemFont(ofSize: 11)
        title.setContentHuggingPriority(.required, for: .vertical)
        hint.setContentHuggingPriority(.required, for: .vertical)
        preview.setContentHuggingPriority(.defaultLow, for: .vertical)
        preview.imageScaling = .scaleProportionallyDown
        for view in [title, preview, hint] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        preview.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        preview.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: topAnchor, constant: 16),
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            preview.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 12),
            preview.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            preview.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            preview.bottomAnchor.constraint(equalTo: hint.topAnchor, constant: -12),
            hint.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            hint.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -16)
        ])
        preview.imageAlignment = .alignTop
        toolTip = "Retour au terminal (Esc)"
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func mouseDown(with event: NSEvent) { onReturn?() }

    private var lastScreen: TerminalContentSnapshot?

    func capture(_ screen: TerminalContentSnapshot) {
        // A covered SwiftTerm view may have no backing image. Its live grid
        // also follows the CLI when the viewport was left in scrollback.
        guard screen != lastScreen else { return }
        lastScreen = screen
        let dimensions = screen.inputState.dimensions
        guard dimensions.cols > 0, dimensions.rows > 0 else { return }
        let font = NSFont.monospacedSystemFont(ofSize: 16, weight: .regular)
        let step = ("M" as NSString).size(withAttributes: [.font: font]).width
        let height: CGFloat = 20
        let size = NSSize(width: step * CGFloat(dimensions.cols), height: height * CGFloat(dimensions.rows))
        let image = NSImage(size: size)
        image.lockFocus()
        for (index, row) in screen.rows.enumerated() {
            let y = size.height - height * CGFloat(index + 1)
            var start = 0
            while start < row.cells.count {
                let attribute = row.cells[start].attribute
                var end = start + 1
                while end < row.cells.count && row.cells[end].attribute == attribute { end += 1 }
                if !attribute.style.contains(.invisible) {
                    let text = row.cells[start..<end].filter { $0.width > 0 }
                        .map { $0.text.isEmpty || $0.text == "\0" ? " " : $0.text }.joined()
                    let color: NSColor
                    switch attribute.fg {
                    case .trueColor(let r, let g, let b):
                        color = NSColor(srgbRed: CGFloat(r)/255, green: CGFloat(g)/255, blue: CGFloat(b)/255, alpha: 1)
                    case .ansi256(let code) where code < 16:
                        let rgb = SwiftTerm.Color.paleColors[Int(code)]
                        color = NSColor(srgbRed: CGFloat(rgb.red) / 65535, green: CGFloat(rgb.green) / 65535,
                                        blue: CGFloat(rgb.blue) / 65535, alpha: 1)
                    default: color = OpusTheme.cream
                    }
                    (text as NSString).draw(at: NSPoint(x: CGFloat(start) * step, y: y),
                                            withAttributes: [.font: font, .foregroundColor: color])
                }
                start = end
            }
        }
        image.unlockFocus()
        preview.image = image
    }
}
