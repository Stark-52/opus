import AppKit
import OpusArtifactsKit
import Quartz

// A shared QLPreviewPanel follows the responder chain, which changes as
// soon as it takes key from a nonactivating window. Keep ownership explicit.
final class FilePreview: NSPanel {
    private(set) static var current: FilePreview?
    private weak var source: NSView?
    private(set) var url: URL?
    private let restoreInput: () -> Void
    private let navigate: ((UInt16) -> Bool)?
    private var clickMonitor: Any?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    static func owned(by view: NSView) -> FilePreview? {
        guard let current, current.source === view else { return nil }
        return current
    }

    static func dismiss(in host: NSWindow?) {
        guard let host, let current, current.parent === host else { return }
        current.dismiss(restore: false)
    }

    static func present(_ url: URL, from source: NSView, navigate: ((UInt16) -> Bool)? = nil,
                        restoreInput: @escaping () -> Void) {
        guard let host = source.window, host.isVisible, host.isOnActiveSpace,
              !host.isMiniaturized, !source.isHiddenOrHasHiddenAncestor else { return }

        if let existing = owned(by: source), existing.parent === host, existing.isVisible {
            existing.displayFile(url)
            return
        }
        current?.dismiss(restore: false)
        let preview = FilePreview(host: host, source: source, navigate: navigate, restoreInput: restoreInput)
        current = preview
        host.addChildWindow(preview, ordered: .above)
        preview.displayFile(url)
        guard current === preview else { return }
        preview.orderFrontRegardless()
        preview.makeKey()
    }

    private init(host: NSWindow, source: NSView, navigate: ((UInt16) -> Bool)?,
                 restoreInput: @escaping () -> Void) {
        self.source = source
        self.navigate = navigate
        self.restoreInput = restoreInput
        let area = host.screen?.visibleFrame ?? host.frame
        let size = NSSize(width: min(1000, area.width * 0.85), height: min(800, area.height * 0.85))
        super.init(contentRect: NSRect(origin: .zero, size: size),
                   styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        animationBehavior = .none
        hidesOnDeactivate = false
        tabbingMode = .disallowed
        level = host.level
        collectionBehavior = Self.behavior(for: host.collectionBehavior)
        setFrameOrigin(NSPoint(x: area.midX - frame.width / 2, y: area.midY - frame.height / 2))

        let center = NotificationCenter.default
        for name in [NSWindow.willCloseNotification, NSWindow.willMiniaturizeNotification] {
            center.addObserver(self, selector: #selector(hostClosing), name: name, object: host)
        }
        center.addObserver(self, selector: #selector(hostClosing), name: NSApplication.willHideNotification, object: nil)
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) {
            [weak self] event in
            if let self, event.window !== self {
                self.dismiss(restore: event.window === self.parent)
            }
            return event
        }
    }

    static func behavior(for host: NSWindow.CollectionBehavior) -> NSWindow.CollectionBehavior {
        if host.contains(.canJoinAllSpaces) { return QuickTerminalPanel.spaceBehavior }
        return [.transient, .fullScreenAuxiliary]
    }

    func displayFile(_ next: URL) {
        guard Self.current === self, next != url else { return }
        url = next
        title = next.lastPathComponent
        let bounds = contentView?.bounds ?? .zero
        (contentView as? QLPreviewView)?.close()
        if ArtifactClassifier.defaultIsImage(next.path), let image = NSImage(contentsOf: next) {
            // Keep the entire image in this window, including on full-screen Spaces.
            let scroll = NSScrollView(frame: bounds)
            scroll.drawsBackground = false
            scroll.allowsMagnification = true
            scroll.minMagnification = 1
            scroll.maxMagnification = 8
            let picture = NSImageView(frame: scroll.contentView.bounds)
            picture.imageScaling = .scaleProportionallyUpOrDown
            picture.animates = true
            picture.image = image
            picture.autoresizingMask = [.width, .height]
            scroll.documentView = picture
            contentView = scroll
        } else if let view = QLPreviewView(frame: bounds, style: .normal) {
            view.shouldCloseWithWindow = false
            contentView = view
            view.previewItem = next as NSURL
        }
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown {
            let mods = KeyMods.shortcutMods(event.modifierFlags)
            if (mods.isEmpty && [49, 53].contains(event.keyCode))
                || (mods == .command && event.charactersIgnoringModifiers?.lowercased() == "w") {
                if !event.isARepeat { close() }
                return
            }
            if mods.isEmpty, navigate?(event.keyCode) == true { return }
        }
        super.sendEvent(event)
    }

    override func resignKey() {
        super.resignKey()
        // The next key window is unknown inside resignKey. A replacement
        // preview or a newer user choice must win over this callback.
        DispatchQueue.main.async { [weak self] in
            guard let self, Self.current === self, !self.isKeyWindow else { return }
            self.dismiss(restore: NSApp.keyWindow == nil || NSApp.keyWindow === self.parent)
        }
    }

    @objc private func hostClosing() { dismiss(restore: false) }

    override func close() { dismiss(restore: true) }

    private func dismiss(restore: Bool) {
        guard Self.current === self else { return }
        let host = parent
        Self.current = nil
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        host?.removeChildWindow(self)
        orderOut(nil)
        (contentView as? QLPreviewView)?.close()
        super.close()
        guard restore, let host, host.isVisible, host.isOnActiveSpace,
              !host.isMiniaturized, !NSApp.isHidden, source?.window === host else { return }
        if host.styleMask.contains(.nonactivatingPanel) { host.orderFrontRegardless() }
        host.makeKey()
        restoreInput()
    }
}
