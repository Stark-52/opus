import AppKit
import OpusArtifactsKit

final class ReplyDrawerView: ConversationView {
    static let width: CGFloat = DrawerGeometry.width(for: .reply)

    /// Where the copy buttons write. Tests swap in a pasteboard of their own.
    static var pasteboard: NSPasteboard = .general

    var isCodex = false
    private var prepared: ReadingTurn?
    private var pendingPrompt: UInt64?
    var mediaViews: [ReplyMediaView] { cards }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = OpusTheme.panelBackground.cgColor
        // Rounded on the edge facing the terminal only, like the other
        // drawers: this one lives on the left, so its left edge sits flush
        // against the container's.
        layer?.cornerRadius = OpusTheme.radiusControl
        layer?.maskedCorners = [.layerMaxXMinYCorner, .layerMaxXMaxYCorner]
        layer?.masksToBounds = true

        NSLayoutConstraint.activate([
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor, constant: -2 * OpusTheme.insetPanel)
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    var reply: String? {
        get { prepared?.answer?.text }
        set {
            if let newValue { show(ReplyPresentation(text: newValue)) }
            else { reset() }
        }
    }

    override func reset() {
        prepared = nil
        pendingPrompt = nil
        super.reset()
    }

    // A Stop hook can arrive before its final transcript line. Keep its
    // media visible until the history can replace it with the complete turn.
    func show(_ next: ReplyPresentation) {
        guard prepared?.answer?.text != next.text || prepared?.answer?.cwd != next.cwd else { return }
        reset()
        let preview = ReadingTurn(id: ReadingTurn.previewID, prompt: "", directory: next.cwd ?? "", answer: next)
        prepared = preview
        display([preview], codex: isCodex, hasOlder: false)
        followLatest()
    }

    override func present(_ history: ReadingHistory) {
        guard !history.hasNewer, let preview = prepared,
              let text = preview.answer?.text?.trimmingCharacters(in: .whitespacesAndNewlines)
        else { super.present(history); return }
        guard let last = history.turns.last else { return }
        let match = history.turns.last { $0.answer?.text?.hasSuffix(text) == true }
        if match == nil && (pendingPrompt == nil || pendingPrompt == last.id) {
            pendingPrompt = last.id
            var turns = history.turns
            if last.answer == nil {
                turns[turns.count - 1].answer = preview.answer
                turns[turns.count - 1].revision = preview.revision
            } else {
                turns.append(preview)
            }
            let limit = refreshRequest == .latest ? ReadingHistory.pageSize : ReadingHistory.capacity
            display(Array(turns.suffix(limit)), codex: history.codex, hasOlder: history.hasOlder || turns.count > limit)
            return
        }
        prepared = nil
        pendingPrompt = nil
        super.present(history)
        if let match { reveal(match.id) }
    }
}

extension ReplyPresentation {
    func populate(_ stack: NSStackView, inset: CGFloat, preview: ((URL) -> Void)?, stop: @escaping () -> Void) {
        for entry in rows {
            let row: NSView
            switch entry {
            case .text(let block, let index):
                if case .heading = block.kind, let previous = stack.arrangedSubviews.last {
                    stack.setCustomSpacing(18, after: previous)
                }
                row = BlockRow(block: block) {
                    return ReplyMarkdown.section(startingAt: index, in: blocks)
                }
            case .media(let file):
                let card = ReplyMediaView(file)
                card.onPreview = preview
                card.onPlay = stop
                row = card
            }
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor,
                                       constant: -2 * inset).isActive = true
        }
    }
}

// MARK: - One block and its copy button

private final class BlockRow: NSView {
    private let block: ReplyBlock
    private let content: NSView
    private let label: NSTextField
    private let copyButton = CopyButton(title: nil)
    private var tracking: NSTrackingArea?

    init(block: ReplyBlock, copyBlocks: @escaping () -> [ReplyBlock]) {
        self.block = block
        label = block.kind == .table ? NSTextField() : NSTextField(labelWithAttributedString: ReplyRendering.text(for: block))
        label.isSelectable = true
        label.allowsEditingTextAttributes = true
        label.lineBreakMode = .byWordWrapping
        label.maximumNumberOfLines = 0
        label.cell?.wraps = true
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        content = ReplyRendering.container(for: block, around: label)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        copyButton.translatesAutoresizingMaskIntoConstraints = false
        copyButton.onCopy = copyBlocks
        copyButton.toolTip = Self.tooltip(for: block.kind)
        copyButton.alphaValue = 0
        copyButton.isHidden = block.kind == .rule

        addSubview(content)
        addSubview(copyButton)
        let gutter: CGFloat = 22
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: topAnchor),
            content.leadingAnchor.constraint(equalTo: leadingAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -gutter),
            content.bottomAnchor.constraint(equalTo: bottomAnchor),
            copyButton.topAnchor.constraint(equalTo: topAnchor, constant: 1),
            copyButton.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    private static func tooltip(for kind: ReplyBlock.Kind) -> String {
        switch kind {
        case .heading: return "Copier la section"
        case .code: return "Copier le code"
        case .table: return "Copier le tableau"
        default: return "Copier"
        }
    }

    // A wrapping label only knows its height once it knows its width.
    override func layout() {
        super.layout()
        let width = label.frame.width
        if width > 0, abs(label.preferredMaxLayoutWidth - width) > 0.5 {
            label.preferredMaxLayoutWidth = width
            needsLayout = true
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { setButtonShown(true) }
    override func mouseExited(with event: NSEvent) { setButtonShown(false) }

    private func setButtonShown(_ shown: Bool) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            copyButton.animator().alphaValue = shown ? 1 : 0
        }
    }
}

// MARK: - Copy button

/// A borderless "copy" glyph (with an optional title) that turns into a
/// tick for a moment after copying, so a click visibly did something.
final class CopyButton: NSButton {
    var fileURL: URL?
    /// The blocks a click copies (ReplyClipboard says in what form).
    var onCopy: (() -> [ReplyBlock])?
    private let restingTitle: String?
    private var resetWork: DispatchWorkItem?

    init(title: String?) {
        restingTitle = title
        super.init(frame: .zero)
        isBordered = false
        bezelStyle = .regularSquare
        imagePosition = title == nil ? .imageOnly : .imageLeading
        contentTintColor = OpusTheme.cream(0.6)
        font = .systemFont(ofSize: 11)
        target = self
        action = #selector(copyNow)
        show(copied: false)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    private func show(copied: Bool) {
        let symbol = copied ? "checkmark" : "doc.on.doc"
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: copied ? "Copié" : "Copier")?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .regular))
        contentTintColor = copied ? OpusTheme.green : OpusTheme.cream(0.6)
        if let restingTitle {
            attributedTitle = NSAttributedString(string: copied ? "Copié" : restingTitle, attributes: [
                .font: NSFont.systemFont(ofSize: 11),
                .foregroundColor: copied ? OpusTheme.green : OpusTheme.cream(0.6),
            ])
        }
    }

    @objc private func copyNow() {
        let board = ReplyDrawerView.pasteboard
        if let fileURL {
            guard ArtifactClassifier.allowsPreview(fileURL.path) else { return }
            board.clearContents()
            guard board.writeObjects([fileURL as NSURL]) else { return }
        } else {
            guard let blocks = onCopy?(), ReplyClipboard.write(blocks, to: board) else { return }
        }
        show(copied: true)
        resetWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.show(copied: false) }
        resetWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
    }
}

final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

// MARK: - Rendering

enum ReplyRendering {
    static let body = NSFont.systemFont(ofSize: 13)
    static let mono = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)

    static func text(for block: ReplyBlock) -> NSAttributedString {
        switch block.kind {
        case .heading(let level):
            let size: CGFloat = level == 1 ? 18 : (level == 2 ? 16 : 14)
            return inline(block.items.first ?? "", font: .systemFont(ofSize: size, weight: .semibold),
                          color: OpusTheme.cream(0.95))
        case .paragraph:
            return inline(block.items.first ?? "", font: body, color: OpusTheme.cream(0.85))
        case .quote:
            return inline(block.items.first ?? "", font: body, color: OpusTheme.cream(0.65))
        case .list:
            return list(block)
        case .code:
            return NSAttributedString(string: block.items.joined(separator: "\n"),
                                      attributes: [.font: mono, .foregroundColor: OpusTheme.cream(0.9)])
        case .table:
            return NSAttributedString(string: block.copyText)
        case .rule:
            return NSAttributedString(string: "")
        }
    }

    /// Code and tables sit on a darker plate; a quote gets a bar on its
    /// left; everything else is the label alone.
    static func container(for block: ReplyBlock, around label: NSTextField) -> NSView {
        switch block.kind {
        case .table:
            return ReplyTable(rows: ReplyMarkdown.tableCells(block.items))
        case .code:
            let plate = NSView()
            plate.wantsLayer = true
            plate.layer?.backgroundColor = OpusTheme.fieldBackground.cgColor
            plate.layer?.cornerRadius = 6
            plate.translatesAutoresizingMaskIntoConstraints = false
            plate.addSubview(label)
            pin(label, in: plate, inset: 8)
            return plate
        case .quote:
            let holder = NSView()
            holder.translatesAutoresizingMaskIntoConstraints = false
            let bar = NSView()
            bar.wantsLayer = true
            bar.layer?.backgroundColor = OpusTheme.cream(0.25).cgColor
            bar.translatesAutoresizingMaskIntoConstraints = false
            holder.addSubview(bar)
            holder.addSubview(label)
            NSLayoutConstraint.activate([
                bar.leadingAnchor.constraint(equalTo: holder.leadingAnchor),
                bar.topAnchor.constraint(equalTo: holder.topAnchor),
                bar.bottomAnchor.constraint(equalTo: holder.bottomAnchor),
                bar.widthAnchor.constraint(equalToConstant: 2),
                label.leadingAnchor.constraint(equalTo: bar.trailingAnchor, constant: 8),
                label.trailingAnchor.constraint(equalTo: holder.trailingAnchor),
                label.topAnchor.constraint(equalTo: holder.topAnchor),
                label.bottomAnchor.constraint(equalTo: holder.bottomAnchor),
            ])
            return holder
        case .rule:
            let line = NSView()
            line.wantsLayer = true
            line.layer?.backgroundColor = OpusTheme.cream(0.12).cgColor
            line.translatesAutoresizingMaskIntoConstraints = false
            line.heightAnchor.constraint(equalToConstant: 1).isActive = true
            return line
        default:
            let holder = NSView()
            holder.translatesAutoresizingMaskIntoConstraints = false
            holder.addSubview(label)
            pin(label, in: holder, inset: 0)
            return holder
        }
    }

    private static func pin(_ view: NSView, in parent: NSView, inset: CGFloat) {
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: parent.topAnchor, constant: inset),
            view.leadingAnchor.constraint(equalTo: parent.leadingAnchor, constant: inset),
            view.trailingAnchor.constraint(equalTo: parent.trailingAnchor, constant: -inset),
            view.bottomAnchor.constraint(equalTo: parent.bottomAnchor, constant: -inset),
        ])
    }

    /// One line per item, the marker hanging in its own column so wrapped
    /// lines align with the text rather than with the bullet.
    private static func list(_ block: ReplyBlock) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for (index, (marker, item)) in zip(block.markers, block.items).enumerated() {
            let depth = CGFloat(marker.prefix { $0 == " " }.count / 2)
            let indent = depth * 14
            let style = NSMutableParagraphStyle()
            style.firstLineHeadIndent = indent
            style.headIndent = indent + 16
            style.tabStops = [NSTextTab(textAlignment: .left, location: indent + 16)]
            style.paragraphSpacing = 3
            style.lineSpacing = 2
            let token = marker.trimmingCharacters(in: .whitespaces)
            let bullet = token.first?.isNumber == true ? token : (depth > 0 ? "◦" : "•")
            result.append(NSAttributedString(string: bullet + "\t", attributes: [
                .font: body, .foregroundColor: OpusTheme.cream(0.5), .paragraphStyle: style,
            ]))
            let text = NSMutableAttributedString(attributedString: inline(item, font: body, color: OpusTheme.cream(0.85)))
            text.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: text.length))
            result.append(text)
            if index < block.items.count - 1 { result.append(NSAttributedString(string: "\n")) }
        }
        return result
    }

    /// Inline markdown (bold, italic, code, links) as attributed text.
    static func inline(_ markdown: String, font: NSFont, color: NSColor) -> NSAttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        let links = markdown.replacingOccurrences(of: #"!\[\]\((https?://[^)]+)\)"#,
                                                  with: "[$1]($1)", options: .regularExpression)
            .replacingOccurrences(of: #"!\[([^\]]*)\]\((https?://[^)]+)\)"#,
                                                  with: "[$1]($2)", options: .regularExpression)
        guard let parsed = try? AttributedString(markdown: links, options: options) else {
            return ReplyMarkdown.separatingLines(NSAttributedString(string: markdown,
                                                                   attributes: [.font: font, .foregroundColor: color]))
        }

        let result = NSMutableAttributedString()
        for run in parsed.runs {
            var runFont = font
            var runColor = color
            if let intent = run.inlinePresentationIntent {
                if intent.contains(.code) {
                    runFont = .monospacedSystemFont(ofSize: font.pointSize - 1, weight: .regular)
                    runColor = OpusTheme.cyan
                }
                var traits: NSFontDescriptor.SymbolicTraits = []
                if intent.contains(.stronglyEmphasized) { traits.insert(.bold) }
                if intent.contains(.emphasized) { traits.insert(.italic) }
                if !traits.isEmpty {
                    runFont = NSFont(descriptor: runFont.fontDescriptor.withSymbolicTraits(traits),
                                     size: runFont.pointSize) ?? runFont
                }
            }
            var attributes: [NSAttributedString.Key: Any] = [.font: runFont, .foregroundColor: runColor]
            if let link = run.link, let scheme = link.scheme?.lowercased(), ["http", "https", "mailto"].contains(scheme) {
                attributes[.link] = link
                attributes[.foregroundColor] = OpusTheme.cyan
            }
            result.append(NSAttributedString(string: String(parsed[run.range].characters), attributes: attributes))
        }
        for value in TextArtifactScanner.urls(in: result.string) {
            let range = (result.string as NSString).range(of: value)
            guard range.location != NSNotFound, let url = URL(string: value),
                  result.attribute(.link, at: range.location, effectiveRange: nil) == nil else { continue }
            result.addAttributes([.link: url, .foregroundColor: OpusTheme.cyan], range: range)
        }
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 2
        result.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: result.length))
        return ReplyMarkdown.separatingLines(result)
    }
}

private final class ReplyTable: NSView {
    private let rows: [[NSTextField]]
    private var height: NSLayoutConstraint!
    private var stripes: [NSRect] = []
    override var isFlipped: Bool { true }

    init(rows: [[String]]) {
        self.rows = rows.enumerated().map { index, cells in
            cells.map { cell in
                let field = NSTextField(wrappingLabelWithString: "")
                field.attributedStringValue = ReplyRendering.inline(
                    cell, font: .systemFont(ofSize: 12, weight: index == 0 ? .semibold : .regular),
                    color: OpusTheme.cream(index == 0 ? 0.96 : 0.83))
                field.isSelectable = true
                field.allowsEditingTextAttributes = true
                return field
            }
        }
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.masksToBounds = true
        layer?.backgroundColor = OpusTheme.fieldBackground.cgColor
        height = heightAnchor.constraint(equalToConstant: 1)
        height.isActive = true
        self.rows.joined().forEach { addSubview($0) }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let count = max(1, rows.map(\.count).max() ?? 1)
        let width = bounds.width / CGFloat(count)
        guard width > 0 else { return }
        let limit = NSRect(x: 0, y: 0, width: max(1, width - 12), height: 100000)
        var y: CGFloat = 0
        stripes = []
        for (index, cells) in rows.enumerated() {
            let h = ceil(cells.map { $0.cell?.cellSize(forBounds: limit).height ?? 16 }.max() ?? 16)
            for (column, field) in cells.enumerated() {
                field.frame = NSRect(x: CGFloat(column) * width + 6, y: y + 6, width: limit.width, height: h)
            }
            if index.isMultiple(of: 2) { stripes.append(NSRect(x: 0, y: y, width: bounds.width, height: h + 12)) }
            y += h + 12
        }
        if height.constant != y { height.constant = y }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        for (index, rect) in stripes.enumerated() {
            OpusTheme.cream(index == 0 ? 0.10 : 0.04).setFill()
            rect.fill()
        }
    }
}
