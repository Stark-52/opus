import AppKit

struct ImageZoom {
    let fit: CGFloat
    let maximum: CGFloat

    init(pixels: NSSize, viewport: NSSize) {
        fit = min(viewport.width / pixels.width, viewport.height / pixels.height)
        maximum = max(8 * fit, 4)
    }

    func clamped(_ scale: CGFloat) -> CGFloat {
        min(maximum, max(fit, scale))
    }

    func doubleClickScale(backingScale: CGFloat) -> CGFloat {
        clamped(max(fit * 2.5, 1 / backingScale))
    }

    static func wheelFactor(delta: CGFloat, precise: Bool) -> CGFloat {
        let steps = precise ? delta / 40 : delta
        return pow(1.2, min(4, max(-4, steps)))
    }

    static func percentage(_ scale: CGFloat) -> String {
        scale < 0.005 ? "< 1 %" : "\(Int((scale * 100).rounded())) %"
    }

    static func pixelSize(of image: NSImage) -> NSSize {
        let bitmaps = image.representations.compactMap { $0 as? NSBitmapImageRep }
        if let bitmap = bitmaps.max(by: { $0.pixelsWide < $1.pixelsWide }) {
            return NSSize(width: bitmap.pixelsWide, height: bitmap.pixelsHigh)
        }
        return image.size
    }
}

private final class CenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposed: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposed)
        guard let frame = documentView?.frame else { return rect }
        if rect.width > frame.width { rect.origin.x = frame.midX - rect.width / 2 }
        if rect.height > frame.height { rect.origin.y = frame.midY - rect.height / 2 }
        return rect
    }
}

final class ImageZoomView: NSScrollView {
    private let hud = NSView(frame: NSRect(x: 0, y: 0, width: 184, height: 36))
    private let percentage = NSTextField(labelWithString: "")
    private let smaller = NSButton()
    private let larger = NSButton()
    private let fitButton = NSButton()
    private var dragPoint: NSPoint?
    private var limits: ImageZoom?
    private var displayedScale: CGFloat = 0
    private var atFit: Bool { magnification <= minMagnification * 1.000001 }

    init(frame: NSRect, image: NSImage) {
        super.init(frame: frame)
        contentView = CenteringClipView(frame: bounds)
        drawsBackground = false
        allowsMagnification = true
        // One document unit per source pixel, independent of the file's DPI.
        let picture = NSImageView(frame: NSRect(origin: .zero, size: ImageZoom.pixelSize(of: image)))
        picture.imageScaling = .scaleAxesIndependently
        picture.animates = true
        picture.image = image
        documentView = picture
        buildHUD()
        updateLimits(fitting: true)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override func setFrameSize(_ newSize: NSSize) {
        let fitting = limits == nil || atFit
        let visible = contentView.bounds
        super.setFrameSize(newSize)
        updateLimits(fitting: fitting)
        if !atFit {
            pan(dx: visible.midX - contentView.bounds.midX, dy: visible.midY - contentView.bounds.midY)
        }
    }

    private func updateLimits(fitting: Bool) {
        guard let pixels = documentView?.frame.size, pixels.width > 0, pixels.height > 0,
              bounds.width > 0, bounds.height > 0 else { return }
        let zoom = ImageZoom(pixels: pixels, viewport: bounds.size)
        limits = zoom
        if zoom.maximum < minMagnification { minMagnification = zoom.fit }
        maxMagnification = zoom.maximum
        minMagnification = zoom.fit
        setScale(fitting ? zoom.fit : magnification)
        contentView.scroll(to: contentView.constrainBoundsRect(contentView.bounds).origin)
        updateHUD()
    }

    private func setScale(_ value: CGFloat, at point: NSPoint? = nil) {
        guard let limits else { return }
        let visible = contentView.bounds
        setMagnification(limits.clamped(value), centeredAt: point ?? NSPoint(x: visible.midX, y: visible.midY))
    }

    @objc func zoomIn() { setScale(magnification * 1.25) }
    @objc func zoomOut() { setScale(magnification / 1.25) }
    @objc func fit() { setScale(minMagnification) }

    func handleKey(_ code: UInt16, mods: NSEvent.ModifierFlags) -> Bool {
        switch (code, mods) {
        case (24, .command), (69, .command), (69, []): zoomIn()
        case (27, .command), (78, .command), (78, []): zoomOut()
        case (29, .command): fit()
        default: return false
        }
        return true
    }

    override func scrollWheel(with event: NSEvent) {
        let precise = event.hasPreciseScrollingDeltas
        if precise && event.modifierFlags.intersection([.command, .option]).isEmpty {
            // A scroll view without scrollers can ignore precise wheel events.
            let dy = contentView.isFlipped ? -event.scrollingDeltaY : event.scrollingDeltaY
            pan(dx: -event.scrollingDeltaX / magnification, dy: dy / magnification)
            return
        }
        let delta = event.scrollingDeltaY == 0 ? event.scrollingDeltaX : event.scrollingDeltaY
        let factor = ImageZoom.wheelFactor(delta: delta, precise: precise)
        setScale(magnification * factor, at: contentView.convert(event.locationInWindow, from: nil))
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit?.isDescendant(of: contentView) == true ? self : hit
    }

    override func mouseDown(with event: NSEvent) {
        let point = contentView.convert(event.locationInWindow, from: nil)
        if event.clickCount == 2, let limits {
            let target = limits.doubleClickScale(backingScale: window?.backingScaleFactor ?? 1)
            setScale(atFit ? target : limits.fit, at: point)
        } else if !atFit {
            dragPoint = point
            contentView.documentCursor = .closedHand
            NSCursor.closedHand.set()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let dragPoint else { return }
        let point = contentView.convert(event.locationInWindow, from: nil)
        pan(dx: dragPoint.x - point.x, dy: dragPoint.y - point.y)
    }

    private func pan(dx: CGFloat, dy: CGFloat) {
        let next = contentView.bounds.offsetBy(dx: dx, dy: dy)
        contentView.scroll(to: contentView.constrainBoundsRect(next).origin)
        reflectScrolledClipView(contentView)
    }

    override func mouseUp(with event: NSEvent) {
        guard dragPoint != nil else { return }
        dragPoint = nil
        contentView.documentCursor = atFit ? nil : .openHand
        (atFit ? NSCursor.arrow : NSCursor.openHand).set()
    }

    override func reflectScrolledClipView(_ clipView: NSClipView) {
        super.reflectScrolledClipView(clipView)
        if limits != nil, displayedScale != magnification { updateHUD() }
    }

    private func updateHUD() {
        displayedScale = magnification
        let text = ImageZoom.percentage(magnification)
        if percentage.stringValue != text { percentage.stringValue = text }
        smaller.isEnabled = !atFit
        fitButton.isEnabled = !atFit
        larger.isEnabled = magnification < maxMagnification
        if dragPoint == nil { contentView.documentCursor = atFit ? nil : .openHand }
    }

    override func layout() {
        super.layout()
        hud.setFrameOrigin(NSPoint(x: floor(bounds.midX - hud.frame.width / 2),
                                   y: isFlipped ? bounds.height - hud.frame.height - 14 : 14))
    }

    private func buildHUD() {
        hud.appearance = NSAppearance(named: .darkAqua)
        hud.wantsLayer = true
        hud.layer?.backgroundColor = OpusTheme.panelBackground.cgColor
        hud.layer?.cornerRadius = OpusTheme.radiusPanel
        hud.toolTip = "Pincez, tournez la molette ou faites défiler avec ⌘ ou ⌥ pour zoomer. Double-cliquez pour agrandir ou ajuster."
        addSubview(hud)
        percentage.frame = NSRect(x: 36, y: 9, width: 76, height: 18)
        percentage.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        percentage.alignment = .center
        percentage.textColor = OpusTheme.cream
        percentage.setAccessibilityLabel("Niveau de zoom")
        hud.addSubview(percentage)

        func button(_ button: NSButton, x: CGFloat, symbol: String, title: String, action: Selector) {
            button.frame = NSRect(x: x, y: 3, width: 30, height: 30)
            button.isBordered = false
            button.imagePosition = .imageOnly
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            button.contentTintColor = OpusTheme.cream
            button.toolTip = title
            button.setAccessibilityLabel(title)
            button.target = self
            button.action = action
            hud.addSubview(button)
        }
        button(smaller, x: 6, symbol: "minus", title: "Zoom arrière", action: #selector(zoomOut))
        button(larger, x: 112, symbol: "plus", title: "Zoom avant", action: #selector(zoomIn))
        button(fitButton, x: 148, symbol: "arrow.down.right.and.arrow.up.left",
               title: "Ajuster à la fenêtre", action: #selector(fit))
    }
}
