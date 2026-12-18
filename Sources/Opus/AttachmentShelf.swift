import OpusArtifactsKit
import AppKit
import Quartz

struct AttachmentReturn {
    enum Action { case pass, consume, insert }
    private var inserted = false

    mutating func action(pending: Bool, repeating: Bool) -> Action {
        // Holding Return must not submit the prompt as soon as the shelf clears.
        if repeating { return inserted || pending ? .consume : .pass }
        inserted = pending
        return pending ? .insert : .pass
    }
}

@MainActor
final class AttachmentDraft {
    static let changed = Notification.Name("OpusAttachmentDraftChanged")
    static let shared = AttachmentDraft()

    struct Entry {
        let id = UUID()
        let name: String
        var item: Attachment?
        var failed = false
        var source: Attachment.Source?
    }

    private(set) var entries: [Entry] = []
    private(set) var template: String?
    private var work: Task<Void, Never>?
    private var processing: UUID?

    var ready: Bool { !entries.isEmpty && entries.allSatisfy { $0.item != nil } }

    func takePastes(codex: Bool) -> [String]? {
        guard ready else { return nil }
        for index in entries.indices {
            guard let item = entries[index].item else { continue }
            if !FileManager.default.isReadableFile(atPath: (item.imageURL ?? item.url).path) {
                entries[index].item = nil
                entries[index].failed = true
            }
        }
        guard ready else { next(); return nil }
        let items = entries.compactMap(\.item)
        items.forEach { $0.storage?.inserted = true }
        let chunks = Attachment.pastes(items, codex: codex, template: template)
        clear()
        return chunks
    }

    func add(_ sources: [Attachment.Source], template: String?) {
        if let template { self.template = template }
        for source in sources {
            switch source {
            case .file(let url): entries.append(Entry(name: url.lastPathComponent, source: source))
            case .screenshot: entries.append(Entry(name: "Screenshot", source: source))
            }
        }
        next()
    }

    func remove(_ id: UUID) {
        entries.removeAll { $0.id == id }
        if entries.isEmpty { template = nil }
        if processing == id {
            work?.cancel()
            processing = nil
        }
        next()
    }

    func clear() {
        work?.cancel()
        processing = nil
        entries.removeAll()
        template = nil
        next()
    }

    private func next() {
        NotificationCenter.default.post(name: Self.changed, object: self)
        // Serial preparation bounds peak memory on multi-video drops.
        guard processing == nil, let index = entries.firstIndex(where: { $0.source != nil }),
              let source = entries[index].source else { return }
        let id = entries[index].id
        entries[index].source = nil
        processing = id
        work = Task { [weak self] in
            let item = try? await Attachment.prepare(source)
            guard let self, self.processing == id, let index = self.entries.firstIndex(where: { $0.id == id }) else { return }
            self.entries[index].item = item
            self.entries[index].failed = item == nil
            self.processing = nil
            self.next()
        }
    }

    deinit { work?.cancel() }
}

final class AttachmentShelf: NSView {
    static let height: CGFloat = 66
    private let scroll = NSScrollView()
    private let cards = NSView()
    private let insert = NSButton()
    private let count = NSTextField(labelWithString: "")
    var onInsert: (() -> Void)?
    var onRemove: ((UUID) -> Void)?
    var onPreview: ((URL) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = OpusTheme.panelBackground.cgColor
        layer?.cornerRadius = OpusTheme.radiusControl
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        scroll.documentView = cards
        addSubview(scroll)
        count.font = .monospacedDigitSystemFont(ofSize: 10, weight: .medium)
        count.textColor = OpusTheme.cream(0.65)
        count.alignment = .center
        addSubview(count)
        insert.isBordered = false
        insert.target = self
        insert.action = #selector(insertClicked)
        insert.toolTip = "Insert into the prompt for review. Press Return again to send."
        addSubview(insert)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        scroll.frame = NSRect(x: 8, y: 0, width: max(0, bounds.width - 112), height: bounds.height)
        insert.frame = NSRect(x: bounds.width - 102, y: 10, width: 100, height: 24)
        count.frame = NSRect(x: bounds.width - 102, y: 37, width: 100, height: 16)
    }

    @objc private func insertClicked() { onInsert?() }

    func display(_ entries: [AttachmentDraft.Entry]) {
        let oldX = scroll.contentView.bounds.minX
        cards.subviews.forEach { $0.removeFromSuperview() }
        cards.frame = NSRect(x: 0, y: 0, width: CGFloat(entries.count) * 210, height: Self.height)
        for (index, entry) in entries.enumerated() {
            let card = AttachmentCard(frame: NSRect(x: CGFloat(index * 210), y: 8, width: 204, height: 50),
                                      entry: entry)
            card.remove = { [weak self] in self?.onRemove?(entry.id) }
            card.preview = { [weak self] in
                if let url = entry.item?.url { self?.onPreview?(url) }
            }
            cards.addSubview(card)
        }
        scroll.contentView.scroll(to: NSPoint(x: min(oldX, max(0, cards.frame.width - scroll.bounds.width)), y: 0))
        count.stringValue = entries.count == 1 ? "1 file" : "\(entries.count) files"
        let failed = entries.contains { $0.failed }
        insert.isEnabled = !entries.isEmpty && entries.allSatisfy { $0.item != nil }
        insert.attributedTitle = NSAttributedString(
            string: failed ? "Check files" : insert.isEnabled ? "Insert  ↩" : "Preparing…",
            attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .semibold),
                         .foregroundColor: failed ? OpusTheme.amber : OpusTheme.cyan])
    }
}

private final class AttachmentCard: NSView {
    var remove: (() -> Void)?
    var preview: (() -> Void)?

    init(frame: NSRect, entry: AttachmentDraft.Entry) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = OpusTheme.fieldBackground.cgColor
        layer?.cornerRadius = OpusTheme.radiusControl
        let photo = NSImageView(frame: NSRect(x: 6, y: 6, width: 38, height: 38))
        if let thumbnail = entry.item?.thumbnail {
            photo.image = NSImage(cgImage: thumbnail, size: .zero)
        } else {
            let symbol: String
            switch entry.item {
            case _ where entry.failed: symbol = "exclamationmark.triangle"
            case let item? where item.video != nil: symbol = "film"
            case let item? where item.url.hasDirectoryPath: symbol = "folder"
            case let item? where item.url.pathExtension.lowercased() == "pdf": symbol = "doc.richtext"
            default: symbol = "doc.text"
            }
            photo.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 24, weight: .regular))
            photo.contentTintColor = entry.failed ? OpusTheme.amber : OpusTheme.cyan
        }
        photo.imageScaling = .scaleProportionallyUpOrDown
        photo.wantsLayer = true
        photo.layer?.cornerRadius = 4
        photo.layer?.masksToBounds = true
        addSubview(photo)
        let name = entry.item?.url.lastPathComponent ?? entry.name
        let detail = entry.item?.subtitle ?? (entry.failed ? "Cannot read file" : "Preparing…")
        for (text, y) in [(name, 26), (detail, 8)] {
            let label = NSTextField(labelWithString: text)
            label.frame = NSRect(x: 50, y: CGFloat(y), width: 126, height: 16)
            label.lineBreakMode = y == 26 ? .byTruncatingMiddle : .byTruncatingTail
            label.font = .systemFont(ofSize: y == 26 ? 12 : 11, weight: y == 26 ? .medium : .regular)
            label.textColor = entry.failed ? OpusTheme.amber : OpusTheme.cream(y == 26 ? 1 : 0.65)
            addSubview(label)
        }
        let open = NSButton(frame: NSRect(x: 0, y: 0, width: 176, height: 50))
        open.title = ""
        open.isBordered = false
        open.setAccessibilityLabel("Quick Look \(name), \(detail)")
        open.toolTip = entry.item.map { $0.url.path + "\n" + ($0.video ?? $0.subtitle) }
        open.target = self
        open.action = #selector(previewClicked)
        addSubview(open)
        let close = NSButton(frame: NSRect(x: 176, y: 12, width: 24, height: 26))
        close.isBordered = false
        close.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Remove \(name)")
        close.contentTintColor = OpusTheme.cream(0.65)
        close.target = self
        close.action = #selector(removeClicked)
        close.toolTip = "Remove from prompt"
        addSubview(close)
    }

    required init?(coder: NSCoder) { fatalError() }
    @objc private func previewClicked() { preview?() }
    @objc private func removeClicked() { remove?() }
}

extension TerminalContainerView: QLPreviewPanelDataSource {
    func previewAttachment(_ url: URL) {
        guard activeTerminal != nil else { return }
        isOpeningPreview = true
        focusInput()
        previewURL = url
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            guard let self else { return }
            defer { self.isOpeningPreview = false }
            guard self.previewURL == url, let panel = QLPreviewPanel.shared() else { return }
            panel.updateController()
            panel.reloadData()
            panel.makeKeyAndOrderFront(nil)
        }
    }

    func dismissAttachmentPreview() {
        guard previewURL != nil else { return }
        previewURL = nil
        if QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(),
           panel.dataSource === self { panel.orderOut(nil) }
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { previewURL != nil }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.delegate = nil
        panel.dataSource = self
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { previewURL == nil ? 0 : 1 }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        guard let url = previewURL, !previewFromReply || ArtifactClassifier.allowsPreview(url.path) else { return nil }
        return url as NSURL
    }
}
