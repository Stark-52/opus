import AppKit
import AVKit
import AVFoundation
import QuickLookThumbnailing
import OpusArtifactsKit

extension ReplyMedia {
    var asset: AVURLAsset {
        AVURLAsset(url: url, options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
        ])
    }
}

final class ReplyThumbnail {
    let file: ReplyMedia
    let image: CGImage?
    let detail: String?

    private static let cache: NSCache<NSURL, ReplyThumbnail> = {
        let cache = NSCache<NSURL, ReplyThumbnail>()
        cache.totalCostLimit = 48 * 1024 * 1024
        cache.countLimit = 120
        return cache
    }()

    init(file: ReplyMedia, image: CGImage?, detail: String? = nil) {
        self.file = file
        self.image = image
        self.detail = detail
    }

    func store() {
        Self.cache.setObject(self, forKey: file.url as NSURL, cost: image.map { $0.bytesPerRow * $0.height } ?? 1)
    }

    static func load(_ file: ReplyMedia) async -> ReplyThumbnail? {
        guard !Task.isCancelled, ArtifactClassifier.allowsPreview(file.url.path) else { return nil }
        if let hit = cache.object(forKey: file.url as NSURL), hit.file == file { return hit }
        let image: CGImage?
        var detail: String?
        switch file.kind {
        case .image:
            guard let src = CGImageSourceCreateWithURL(file.url as CFURL, nil) else { return nil }
            image = try? Attachment.scaled(src, limit: 1440)
        case .pdf:
            guard let pdf = CGPDFDocument(file.url as CFURL), let page = pdf.page(at: 1) else { return nil }
            detail = "\(pdf.numberOfPages) " + (pdf.numberOfPages == 1 ? "page" : "pages")
            let box = page.getBoxRect(.cropBox)
            let size = page.rotationAngle % 180 == 0 ? box.size : CGSize(width: box.height, height: box.width)
            guard size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite else { return nil }
            let scale = min(960 / size.width, 520 / size.height)
            guard scale.isFinite, let context = CGContext(data: nil, width: Int(size.width * scale),
                height: Int(size.height * scale), bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { return nil }
            let rect = CGRect(x: 0, y: 0, width: context.width, height: context.height)
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(rect)
            context.concatenate(page.getDrawingTransform(.cropBox, rect: rect, rotate: 0, preserveAspectRatio: true))
            context.drawPDFPage(page)
            image = context.makeImage()
        case .video:
            let asset = file.asset
            if let seconds = try? await asset.load(.duration).seconds, seconds.isFinite {
                detail = Attachment.duration(seconds)
            }
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 1280, height: 720)
            image = try? await generator.image(at: .zero).image
        case .document:
            let request = QLThumbnailGenerator.Request(fileAt: file.url, size: CGSize(width: 48, height: 48),
                                                       scale: 2, representationTypes: .thumbnail)
            image = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).cgImage
        }
        let result = ReplyThumbnail(file: file, image: image, detail: detail)
        result.store()
        return result
    }
}

final class ReplyMediaView: NSView {
    let file: ReplyMedia
    private let poster = NSImageView()
    private let title = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let copyFile = CopyButton(title: nil)
    private let play = NSButton()
    private let preview = NSButton()
    private var player: AVPlayerView?
    private(set) var loading: Task<Void, Never>?
    private var aspect: CGFloat = 16 / 9
    private var height: NSLayoutConstraint!
    var onPreview: ((URL) -> Void)?
    var onPlay: (() -> Void)?

    init(_ file: ReplyMedia) {
        self.file = file
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.backgroundColor = OpusTheme.fieldBackground.cgColor
        layer?.cornerRadius = 9
        layer?.masksToBounds = true
        height = heightAnchor.constraint(equalToConstant: 54)
        height.isActive = true
        title.stringValue = file.url.lastPathComponent
        title.font = .systemFont(ofSize: 12, weight: .medium)
        title.textColor = OpusTheme.cream(0.95)
        title.lineBreakMode = .byTruncatingMiddle
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = OpusTheme.cream(0.64)
        detail.stringValue = file.description
        poster.imageScaling = .scaleProportionallyUpOrDown
        poster.image = NSImage(systemSymbolName: "doc.text", accessibilityDescription: nil)
        if file.kind != .document { poster.imageScaling = .scaleNone }
        poster.contentTintColor = OpusTheme.cream(0.65)
        preview.isTransparent = true
        preview.target = self
        preview.action = #selector(openPreview)
        preview.toolTip = file.url.path
        preview.setAccessibilityLabel("Aperçu de \(title.stringValue)")
        play.isBordered = false
        play.title = ""
        play.image = NSImage(systemSymbolName: "play.circle.fill", accessibilityDescription: "Lire")?
            .withSymbolConfiguration(.init(pointSize: 38, weight: .medium))
        play.contentTintColor = .white
        play.wantsLayer = true
        play.layer?.cornerRadius = 24
        play.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.52).cgColor
        play.isHidden = file.kind != .video
        play.target = self
        play.action = #selector(startPlayback)
        copyFile.fileURL = file.url
        copyFile.toolTip = "Copier le fichier"
        [poster, title, detail, preview, play, copyFile].forEach { addSubview($0) }
        loading = Task { [weak self] in
            guard let thumbnail = await ReplyThumbnail.load(file), !Task.isCancelled, let self else { return }
            if let image = thumbnail.image {
                self.aspect = CGFloat(image.width) / CGFloat(image.height)
                self.poster.imageScaling = .scaleProportionallyUpOrDown
                self.poster.image = NSImage(cgImage: image, size: .zero)
                self.poster.contentTintColor = nil
            }
            if let extra = thumbnail.detail { self.detail.stringValue = extra + "  ·  " + file.description }
            self.needsLayout = true
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit { loading?.cancel() }

    override func layout() {
        super.layout()
        let width = bounds.width
        let compact = file.kind == .document
        let h = compact ? 0 : min(244, max(64, (width / aspect).rounded()))
        if height.constant != h + 54 { height.constant = h + 54 }
        poster.frame = compact ? NSRect(x: 10, y: 8, width: 38, height: 38)
            : NSRect(x: 0, y: 54, width: width, height: h)
        let x: CGFloat = compact ? 56 : 10
        title.frame = NSRect(x: x, y: 26, width: max(0, width - x - 42), height: 18)
        detail.frame = title.frame.offsetBy(dx: 0, dy: -18)
        preview.frame = bounds
        copyFile.frame = NSRect(x: width - 38, y: 11, width: 32, height: 32)
        play.frame = NSRect(x: poster.frame.midX - 24, y: poster.frame.midY - 24, width: 48, height: 48)
        player?.frame = poster.frame
    }

    @objc private func openPreview() {
        guard ArtifactClassifier.allowsPreview(file.url.path) else { return }
        stop()
        onPreview?(file.url)
    }

    @objc private func startPlayback() {
        guard ArtifactClassifier.allowsPreview(file.url.path) else { return }
        onPlay?()
        let view = AVPlayerView(frame: poster.frame)
        view.controlsStyle = .inline
        view.player = AVPlayer(playerItem: AVPlayerItem(asset: file.asset))
        addSubview(view)
        player = view
        view.player?.play()
    }

    func stop() {
        player?.player?.pause()
        player?.player = nil
        player?.removeFromSuperview()
        player = nil
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { stop() }
        super.viewWillMove(toWindow: newWindow)
    }
}
