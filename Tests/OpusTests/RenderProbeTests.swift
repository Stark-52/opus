// RenderProbeTests: real captures of the chrome, for a person (or an agent)
// to look at. Unit tests check what the views are told; these check what
// they draw, which static review of this codebase has missed before.
//
// Skipped unless OPUS_RENDER_PROBE names an existing folder, where each test
// writes its PNG. Needs a logged-in session with the display awake.

import XCTest
import AppKit
import SwiftTerm
@testable import Opus
@testable import OpusArtifactsKit

enum RenderProbe {
    static var folder: String? {
        guard let path = ProcessInfo.processInfo.environment["OPUS_RENDER_PROBE"],
              FileManager.default.fileExists(atPath: path) else { return nil }
        return path
    }

    /// Shows `view` in a borderless window over a dark backdrop, lets it
    /// settle (layout, QuickLook thumbnails), then captures that window.
    static func capture(_ view: NSView, size: NSSize, to path: String) throws {
        let window = present(view, size: size)
        defer { window.close() }
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        try snapshot(window, to: path)
    }

    static func present(_ view: NSView, size: NSSize) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: 80, y: 120), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.backgroundColor = NSColor(calibratedWhite: 0.16, alpha: 1)
        window.level = .floating
        view.frame = NSRect(origin: .zero, size: size)
        view.autoresizingMask = [.width, .height]
        window.contentView = view
        window.orderFrontRegardless()
        return window
    }

    static func snapshot(_ window: NSWindow, to path: String) throws {
        let view = try XCTUnwrap(window.contentView)
        let capture = Process()
        capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        capture.arguments = ["-x", "-o", "-l", "\(window.windowNumber)", path]
        try capture.run()
        capture.waitUntilExit()
        if capture.terminationStatus != 0 {
            // A sandbox can allow AppKit drawing but deny screen capture.
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            window.backgroundColor.setFill()
            NSRect(origin: .zero, size: NSSize(width: bitmap.pixelsWide, height: bitmap.pixelsHigh))
                .fill(using: .destinationOver)
            NSGraphicsContext.restoreGraphicsState()
            let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try data.write(to: URL(fileURLWithPath: path))
        }
    }

    /// A small solid-gradient PNG on disk, so QuickLook has something to draw.
    static func image(named name: String, in folder: String, hue: CGFloat) -> String {
        let path = (folder as NSString).appendingPathComponent(name)
        let image = NSImage(size: NSSize(width: 256, height: 256), flipped: false) { rect in
            NSGradient(starting: NSColor(hue: hue, saturation: 0.7, brightness: 0.9, alpha: 1),
                       ending: NSColor(hue: hue + 0.2, saturation: 0.6, brightness: 0.5, alpha: 1))?
                .draw(in: rect, angle: 45)
            return true
        }
        if let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            FileManager.default.createFile(atPath: path, contents: png)
        }
        return path
    }
}

final class RenderProbeTests: XCTestCase {
    private func folderOrSkip() throws -> String {
        guard let folder = RenderProbe.folder else { throw XCTSkip("OPUS_RENDER_PROBE not set") }
        return folder
    }

    @MainActor
    func testRenderImageZoom() throws {
        let out = try folderOrSkip()
        let grid = NSImage(size: NSSize(width: 1920, height: 1080), flipped: false) { rect in
            NSColor.white.setFill()
            rect.fill()
            for index in 0..<36 {
                let cell = NSRect(x: (index % 6) * 320, y: (index / 6) * 180, width: 320, height: 180)
                NSColor(hue: CGFloat(index) / 36, saturation: 0.55, brightness: 0.65, alpha: 1).setFill()
                cell.insetBy(dx: 4, dy: 4).fill()
                ("Vue \(index + 1)" as NSString).draw(at: NSPoint(x: cell.minX + 24, y: cell.midY),
                    withAttributes: [.font: NSFont.systemFont(ofSize: 28, weight: .semibold),
                                     .foregroundColor: NSColor.white])
                ("Détail à vérifier, 12 pt" as NSString).draw(at: NSPoint(x: cell.minX + 24, y: cell.midY - 20),
                    withAttributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.white])
            }
            return true
        }
        let image = try XCTUnwrap(NSImage(data: XCTUnwrap(grid.tiffRepresentation)))
        let frame = NSRect(x: 0, y: 0, width: 800, height: 540)
        let view = ImageZoomView(frame: frame, image: image)
        let window = RenderProbe.present(view, size: frame.size)
        defer { window.close() }
        for state in ["fit", "zoomed"] {
            if state == "zoomed" { view.magnification = view.minMagnification * 4 }
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
            try RenderProbe.snapshot(window, to: (out as NSString).appendingPathComponent("image-\(state).png"))
        }
    }

    func testRenderTabStripWithACodeModeTab() throws {
        let out = try folderOrSkip()
        let strip = ChromeTabStrip(frame: .zero)
        strip.titles = ["Refonte du site", "Analyse des logs", "Codex · Tests"]
        strip.states = [.working, .needsInput, .idle]
        strip.codeModes = [false, true, false]
        strip.codexTabs = [false, false, true]
        strip.activeIndex = 1
        try RenderProbe.capture(strip, size: NSSize(width: 520, height: 32),
                                to: (out as NSString).appendingPathComponent("tab-strip-code-mode.png"))
    }

    @MainActor
    func testRenderAttachments() async throws {
        let out = try folderOrSkip()
        let folder = URL(fileURLWithPath: out)
        func photo(_ name: String, _ hue: CGFloat) async throws -> Attachment {
            let path = RenderProbe.image(named: name, in: out, hue: hue)
            return try await Attachment.prepare(.file(URL(fileURLWithPath: path)))
        }
        let image = try await photo("Colour study.png", 0.48)
        let movie = folder.appendingPathComponent("Walkthrough.mov")
        let clip: Attachment
        if FileManager.default.fileExists(atPath: movie.path) {
            clip = try await Attachment.prepare(.file(movie))
            XCTAssertNotNil(clip.thumbnail)
            XCTAssertTrue(clip.reference.contains("fps"))
            XCTAssertTrue(clip.reference.contains("audio"))
            XCTAssertTrue(clip.reference.contains(".jpg"))
        } else {
            let poster = try await photo("Poster.png", 0.04)
            let thumbnail = try XCTUnwrap(poster.thumbnail)
            clip = await Attachment.sampledMovie(movie, seconds: 24, metadata: ["0:24", "8 MB"]) { (thumbnail, $0) }
        }
        let document = Attachment(url: folder.appendingPathComponent("Review notes.pdf"), subtitle: "PDF · 4 pages")
        for codex in [false, true] {
            let container = NSView()
            let terminal = TerminalView(frame: NSRect(x: 0, y: 0, width: 820, height: 190))
            terminal.nativeBackgroundColor = .clear
            terminal.nativeForegroundColor = OpusTheme.cream
            terminal.feed(text: "\r\n\r\n  \(codex ? "›" : "❯") Compare the colours in these files.")
            let tabs = ChromeTabStrip(frame: .zero)
            tabs.titles = ["Claude", "Code mode", "Codex"]
            tabs.states = [.idle, .idle, .idle]
            tabs.codeModes = [false, true, false]
            tabs.codexTabs = [false, false, true]
            tabs.activeIndex = codex ? 2 : 0
            let buttons = ChromeButtonBar(frame: .zero)
            let shelf = AttachmentShelf(frame: .zero)
            let views = ChromeViews(top: ChromeBar(edge: .minY), bottom: ChromeBar(edge: .maxY),
                                    tabs: tabs, buttons: buttons, status: ChromeStatusView(frame: .zero),
                                    terminal: terminal, shelf: shelf)
            _ = ChromeArrangement.arrange(views, in: container, layout: codex ? .singleBottomBar : .toolbarAndStatus)
            shelf.heightAnchor.constraint(equalToConstant: AttachmentShelf.height).isActive = true
            var entries = [image, clip, document].map { AttachmentDraft.Entry(name: $0.url.lastPathComponent, item: $0) }
            if codex { entries.remove(at: 2) }
            shelf.display(entries)
            let name = codex ? "attachments-codex.png" : "attachments-claude.png"
            try RenderProbe.capture(container, size: NSSize(width: codex ? 640 : 840, height: 248),
                                    to: folder.appendingPathComponent(name).path)
        }
    }

    func testRenderArtifactsDrawer() throws {
        let out = try folderOrSkip()
        let files = (out as NSString).appendingPathComponent("artifacts-fixtures")
        try? FileManager.default.createDirectory(atPath: files, withIntermediateDirectories: true)
        let now = Date()
        func file(_ name: String, _ kind: ArtifactKind, minutesAgo: Double) -> Artifact {
            let path = (files as NSString).appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: Data("x".utf8)) }
            return Artifact(key: path, kind: kind, resolvedPath: path, urlString: nil,
                            timestamp: now.addingTimeInterval(-minutesAgo * 60))
        }
        func image(_ name: String, hue: CGFloat, minutesAgo: Double) -> Artifact {
            let path = RenderProbe.image(named: name, in: files, hue: hue)
            return Artifact(key: path, kind: .image, resolvedPath: path, urlString: nil,
                            timestamp: now.addingTimeInterval(-minutesAgo * 60))
        }
        let artifacts = [
            image("cover-v3.png", hue: 0.05, minutesAgo: 2),
            image("affiche.png", hue: 0.75, minutesAgo: 3),
            file("devis-client.pdf", .file, minutesAgo: 4),
            file("DrawerDock.swift", .file, minutesAgo: 5),
            image("post-ig.png", hue: 0.12, minutesAgo: 30 * 60),
            image("banner.png", hue: 0.5, minutesAgo: 30 * 60 + 5),
            file("chrome-design.md", .file, minutesAgo: 30 * 60 + 10),
        ]
        let drawer = ArtifactsDrawerView(frame: NSRect(x: 0, y: 0, width: 300, height: 600))
        drawer.update(artifacts: artifacts, hasSession: true, hasTranscript: true)
        try RenderProbe.capture(drawer, size: NSSize(width: 300, height: 600),
                                to: (out as NSString).appendingPathComponent("artifacts.png"))
    }

    /// Two folder rows, the second under the pointer: its Finder button
    /// beside the path, never on it.
    func testRenderArtifactRowWithTheFinderButton() throws {
        let out = try folderOrSkip()
        let folder = (out as NSString).appendingPathComponent("Movies/projet/rendus/lot0/turntable")
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let stack = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 104))
        stack.wantsLayer = true
        stack.layer?.backgroundColor = OpusTheme.panelBackground.cgColor
        for (index, hovered) in [false, true].enumerated() {
            let cell = ArtifactCellView(frame: NSRect(x: 0, y: CGFloat(1 - index) * 52, width: 300, height: 52))
            cell.configure(artifact: Artifact(key: folder, kind: .folder, resolvedPath: folder, urlString: nil))
            if hovered, let event = NSEvent.enterExitEvent(with: .mouseEntered, location: .zero, modifierFlags: [],
                                                           timestamp: 0, windowNumber: 0, context: nil,
                                                           eventNumber: 0, trackingNumber: 0, userData: nil) {
                cell.mouseEntered(with: event)
            }
            stack.addSubview(cell)
        }
        try RenderProbe.capture(stack, size: stack.frame.size,
                                to: (out as NSString).appendingPathComponent("artifact-row-finder.png"))
    }

    /// The top bar of layout A as the container builds it: tabs on the left,
    /// buttons on the right, over the panel's dark tint.
    static func toolbar(width: CGFloat) -> NSView {
        let bar = ChromeBar(edge: .minY)
        let tabs = ChromeTabStrip(frame: .zero)
        tabs.titles = ["Fonctionnalité des mods", "Publication Instagram programmée"]
        tabs.states = [.working, .done]
        tabs.activeIndex = 0
        let buttons = ChromeButtonBar(frame: .zero)
        buttons.activeDrawer = .reply
        bar.addSubview(tabs)
        bar.addSubview(buttons)
        NSLayoutConstraint.activate([
            tabs.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: OpusTheme.insetPanel),
            tabs.topAnchor.constraint(equalTo: bar.topAnchor),
            tabs.bottomAnchor.constraint(equalTo: bar.bottomAnchor),
            tabs.trailingAnchor.constraint(equalTo: buttons.leadingAnchor, constant: -12),
            buttons.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -10),
            buttons.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
        ])
        return bar
    }

    func testRenderToolbarWithTwoTabs() throws {
        let out = try folderOrSkip()
        let host = NSView()
        let bar = Self.toolbar(width: 900)
        host.addSubview(bar)
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            bar.topAnchor.constraint(equalTo: host.topAnchor),
            bar.heightAnchor.constraint(equalToConstant: ChromeArrangement.toolbarHeight),
        ])
        try RenderProbe.capture(host, size: NSSize(width: 900, height: 60),
                                to: (out as NSString).appendingPathComponent("toolbar.png"))
    }

    /// The bottom bar of layout A: memory on the left, figures on the right.
    static func statusBar() -> NSView {
        let bar = ChromeBar(edge: .maxY)
        let status = ChromeStatusView(frame: .zero)
        let resets = Date().addingTimeInterval(3 * 86_400)
        status.memory = "mémoire : Atelier · Jeu: v.2"
        status.contextFraction = 0.357
        status.usage = [UsageWindow(kind: .fiveHour, percent: 2, resetsAt: resets),
                        UsageWindow(kind: .sevenDay, percent: 23, resetsAt: resets)]
        bar.addSubview(status)
        NSLayoutConstraint.activate([
            status.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: OpusTheme.insetPanel),
            status.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -OpusTheme.insetPanel),
            status.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
        ])
        return bar
    }

    func testRenderStatusBar() throws {
        let out = try folderOrSkip()
        let host = NSView()
        let bar = Self.statusBar()
        host.addSubview(bar)
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: host.bottomAnchor),
            bar.heightAnchor.constraint(equalToConstant: ChromeArrangement.statusBarHeight),
        ])
        try RenderProbe.capture(host, size: NSSize(width: 900, height: 50),
                                to: (out as NSString).appendingPathComponent("status.png"))
    }

    /// A whole window in each layout: the bars as the container arranges
    /// them around a terminal showing a Claude Code screen.
    func testRenderLayoutAAndB() throws {
        let out = try folderOrSkip()
        for (layout, name) in [(ChromeLayout.toolbarAndStatus, "layout-a.png"), (.singleBottomBar, "layout-b.png")] {
            let container = NSView()
            container.wantsLayer = true
            container.layer?.backgroundColor = NSColor(calibratedWhite: 0.11, alpha: 1).cgColor
            let terminal = TerminalView(frame: NSRect(x: 0, y: 0, width: 872, height: 420))
            terminal.nativeBackgroundColor = .clear
            terminal.nativeForegroundColor = NSColor(calibratedWhite: 0.85, alpha: 1)
            terminal.feed(text: [
                "\u{1b}[2m⏺\u{1b}[0m 680 tests passent, dont les 5 nouveaux. Je commite les deux dépôts.",
                "\u{1b}[2m  ⎿ 53101d6 Name the session's loaded memory domains on the status rail\u{1b}[0m",
                "",
                "\u{1b}[2m" + String(repeating: "─", count: 104) + "\u{1b}[0m",
                "❯ ",
                "\u{1b}[2m" + String(repeating: "─", count: 104) + "\u{1b}[0m",
                "  \u{1b}[31m▸▸ bypass permissions on\u{1b}[0m \u{1b}[2m(shift+tab to cycle)\u{1b}[0m",
            ].joined(separator: "\r\n"))
            let tabs = ChromeTabStrip(frame: .zero)
            tabs.titles = ["Fonctionnalité des mods", "Publication Instagram programmée"]
            tabs.states = [.working, .done]
            let status = ChromeStatusView(frame: .zero)
            let resets = Date().addingTimeInterval(3 * 86_400)
            status.memory = "mémoire : socle"
            status.contextFraction = 0.357
            status.usage = [UsageWindow(kind: .fiveHour, percent: 2, resetsAt: resets),
                            UsageWindow(kind: .sevenDay, percent: 23, resetsAt: resets)]
            _ = ChromeArrangement.arrange(
                ChromeViews(top: ChromeBar(edge: .minY), bottom: ChromeBar(edge: .maxY), tabs: tabs,
                            buttons: ChromeButtonBar(frame: .zero), status: status, terminal: terminal),
                in: container, layout: layout)
            try RenderProbe.capture(container, size: NSSize(width: 900, height: 500),
                                    to: (out as NSString).appendingPathComponent(name))
        }
    }

    /// A reply copied from the reply drawer, then pasted the way a Cocoa
    /// editor (Notes, Mail, TextEdit) pastes it, on a light page and a dark
    /// one. The HTML and RTF land beside the captures for a browser and
    /// Quick Look.
    func testRenderReplyCopyPastedIntoATextView() throws {
        let out = try folderOrSkip()
        let reply = """
        ## Ce qui change

        Le **scroll** reste en place, voir `ScrollFollowTests` et [la doc](https://example.com). Déjà testé.

        - premier point, *en italique*
          - un sous-point
        - second point

        1. un
        2. deux

        ```swift
        let x = 1 < 2
        ```

        | Fichier | État |
        |---|---|
        | `Opus.app` | **installé** |

        > Salut, voilà les étapes :
        >
        > 1. Ouvrir la console.
        > 2. Filmer les vidéos :
        >    • Mobile : connexion du compte.
        >    • Web : lancement du **direct**.
        >
        > Vas-y doucement.
        """
        let board = NSPasteboard(name: NSPasteboard.Name("opus-render-probe-paste"))
        defer { board.releaseGlobally() }
        XCTAssertTrue(ReplyClipboard.write(ReplyMarkdown.blocks(reply), to: board))
        try XCTUnwrap(board.string(forType: .html)).write(toFile: (out as NSString).appendingPathComponent("reply-copy.html"),
                                                         atomically: true, encoding: .utf8)
        try XCTUnwrap(board.data(forType: .rtf)).write(to: URL(fileURLWithPath: (out as NSString).appendingPathComponent("reply-copy.rtf")))

        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 520, height: 680))
            text.appearance = NSAppearance(named: appearance)
            text.usesAdaptiveColorMappingForDarkAppearance = true
            text.textContainerInset = NSSize(width: 16, height: 16)
            XCTAssertTrue(text.readSelection(from: board))
            print("reply probe pasted as", text.preferredPasteboardType(from: board.types ?? [], restrictedToTypesFrom: nil) ?? "none")
            try RenderProbe.capture(text, size: NSSize(width: 520, height: 680),
                                    to: (out as NSString).appendingPathComponent("reply-pasted-\(name).png"))
        }
    }

    /// The reply drawer drawing a message drafted as a quote: its lines,
    /// list and sub-points each on their own line, as Claude wrote them.
    func testRenderReplyDrawerWithAQuotedMessage() throws {
        let out = try folderOrSkip()
        let drawer = ReplyDrawerView(frame: NSRect(x: 0, y: 0, width: ReplyDrawerView.width, height: 420))
        drawer.reply = """
        Voici le message :

        > Salut, voilà les étapes :
        >
        > 1. Ouvrir la console.
        > 2. Filmer les vidéos :
        >    • Mobile : connexion du compte.
        >    • Web : lancement du **direct**.
        >
        > Vas-y doucement.

        1. Premier point
           avec sa suite sur une autre ligne.
        2. Second point
        """
        try RenderProbe.capture(drawer, size: NSSize(width: ReplyDrawerView.width, height: 420),
                                to: (out as NSString).appendingPathComponent("reply-drawer-quote.png"))
    }
}

extension RenderProbeTests {
    func testRenderCodexAvatars() throws {
        let out = URL(fileURLWithPath: try folderOrSkip())
        let states: [(PaneActivity, String)] = [(.idle, "idle"), (.working, "working"),
                                                (.needsInput, "waiting"), (.done, "done")]
        for (state, name) in states {
            let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 400, pixelsHigh: 200,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0))
            let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            OpusTheme.fieldBackground.setFill()
            NSRect(x: 0, y: 0, width: 400, height: 200).fill()
            let pose = ClaudeAvatar.pose(state, time: 0.18) ?? ClaudeAvatar.Pose(eyes: .closed, asleep: true)
            ClaudeAvatar.draw(pose, color: OpusTheme.activityColor(state) ?? OpusTheme.cream(0.5),
                              in: ClaudeAvatar.fittedRect(in: NSRect(x: 20, y: 20, width: 160, height: 160)))
            CodexAvatar.draw(CodexAvatar.pose(state, time: 0.18), in: NSRect(x: 220, y: 20, width: 160, height: 160))
            NSGraphicsContext.restoreGraphicsState()
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                .write(to: out.appendingPathComponent("avatars-\(name).png"))
        }
        let strip = ChromeTabStrip(frame: .zero)
        strip.titles = ["Claude", "Idle", "Working", "Waiting", "Done"]
        strip.codexTabs = [false, true, true, true, true]
        strip.states = [.working] + states.map { $0.0 }
        try RenderProbe.capture(strip, size: NSSize(width: 520, height: 32),
                                to: out.appendingPathComponent("avatars-strip.png").path)
    }
}

extension RenderProbeTests {
    @MainActor
    func testRenderMediaReplies() async throws {
        let out = try folderOrSkip()
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("Preview-" + UUID().uuidString.prefix(8))
        let folder = root.appendingPathComponent("Exports")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let day = try ReplyFixtures.landscape(night: false, at: folder.appendingPathComponent("Soleil levant.png"))
        let poster = folder.appendingPathComponent("Nuit.png")
        let night = try ReplyFixtures.landscape(night: true, at: poster)
        try ReplyFixtures.pdf(at: folder.appendingPathComponent("Planche.pdf"), image: day)
        try "Teintes chaudes et ombres violettes.".write(to: folder.appendingPathComponent("Notes.txt"),
                                                        atomically: true, encoding: .utf8)
        let movie = folder.appendingPathComponent("Crépuscule.mp4")
        let encoder = Process()
        encoder.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        encoder.arguments = ["ffmpeg", "-loglevel", "error", "-loop", "1", "-i", poster.path,
                             "-t", "4", "-r", "12", "-pix_fmt", "yuv420p", "-vf", "fade=out:st=3:d=1", movie.path]
        try encoder.run()
        encoder.waitUntilExit()
        if encoder.terminationStatus != 0 { try Data().write(to: movie) }
        let clip = try XCTUnwrap(ReplyMedia(path: movie.path, cwd: folder.path))
        let decoded = await ReplyThumbnail.load(clip)
        if decoded?.image == nil {
            // VideoToolbox is unavailable in some test sandboxes.
            print("Video poster from source artwork. Encoder status", encoder.terminationStatus,
                  "AVFoundation duration", decoded?.detail ?? "unavailable")
            ReplyThumbnail(file: clip, image: night, detail: decoded?.detail ?? "0:04").store()
        } else {
            print("Video poster decoded by AVFoundation")
            XCTAssertEqual(decoded?.detail, "0:04")
        }
        let answer = """
        # Du matin au crépuscule
        **Deux ambiances** pour le même relief. Le soleil descend derrière les crêtes et laisse place aux étoiles.

        ![Aube](<Soleil levant.png>)

        [Voir la transition](Crépuscule.mp4)

        ## Détails de livraison
        | Fichier | Format | Usage |
        | --- | --- | --- |
        | **Paysage** | PNG | Couverture |
        | Transition | H.264 | Boucle courte |

        1. Garder la première image pour la couverture.
           - Conserver les ombres.
           - Laisser le ciel dégagé.
        2. Vérifier le fondu sur les quatre dernières images.

        > Les deux versions partagent la même palette.

        `Planche.pdf`

        Notes.txt

        ```sh
        open "Soleil levant.png"
        ```
        """
        let presentation = ReplyPresentation(text: answer, cwd: folder.path)
        for codex in [false, true] {
            let drawer = ReplyDrawerView(frame: .zero)
            drawer.isCodex = codex
            drawer.show(presentation)
            XCTAssertEqual(drawer.mediaViews.count, 4)
            for view in drawer.mediaViews where view.file.kind != .document {
                await view.loading?.value
                let thumbnail = await ReplyThumbnail.load(view.file)
                XCTAssertNotNil(thumbnail?.image)
            }
            let name = codex ? "codex" : "claude"
            try RenderProbe.capture(drawer, size: NSSize(width: 440, height: 1270),
                                    to: "\(out)/reply-\(name).png")
        }
        for codex in [false, true] {
            try await renderReading(codex: codex, folder: folder, out: out)
        }
        var parser = CodexArtifactExtractor(cwd: folder.path)
        let row: [String: Any] = ["type": "event_msg", "timestamp": ISO8601DateFormatter().string(from: Date()),
                                  "payload": ["type": "task_complete", "last_agent_message": answer]]
        let list = parser.candidates(fromLine: try JSONSerialization.data(withJSONObject: row))
            .compactMap { ArtifactClassifier.classify($0) }
        let artifacts = ArtifactStore.merge(existing: [], incoming: list)
        XCTAssertEqual(artifacts.count, 4)
        let drawer = ArtifactsDrawerView(frame: NSRect(x: 0, y: 0, width: 390, height: 480))
        drawer.isCodex = true
        let window = RenderProbe.present(drawer, size: NSSize(width: 390, height: 420))
        defer { window.close() }
        drawer.update(artifacts: artifacts, hasSession: true, hasTranscript: true)
        drawer.layoutSubtreeIfNeeded()
        try await Task.sleep(nanoseconds: 1_500_000_000)
        try RenderProbe.snapshot(window, to: "\(out)/artifacts-codex.png")
    }
}

extension RenderProbeTests {
    @MainActor
    private func renderReading(codex: Bool, folder: URL, out: String) async throws {
        let name = codex ? "Codex" : "Claude"
        let size = NSSize(width: 1030, height: 1280)
        let container = NSView(frame: NSRect(origin: .zero, size: size))
        let terminal = TerminalView(frame: container.bounds)
        terminal.nativeBackgroundColor = .clear
        terminal.nativeForegroundColor = OpusTheme.cream
        terminal.font = .monospacedSystemFont(ofSize: 17, weight: .regular)
        let tabs = ChromeTabStrip(frame: .zero)
        tabs.titles = ["Paysages", "Notes de montage"]
        tabs.states = [.working, .idle]
        tabs.codeModes = [false, false]
        tabs.codexTabs = [codex, !codex]
        tabs.activeIndex = 0
        let buttons = ChromeButtonBar(frame: .zero)
        buttons.reading = true
        buttons.activeDrawer = .reply
        let area = NSView()
        let chrome = ChromeViews(top: ChromeBar(edge: .minY), bottom: ChromeBar(edge: .maxY),
                                 tabs: tabs, buttons: buttons, status: ChromeStatusView(frame: .zero), terminal: area)
        _ = ChromeArrangement.arrange(chrome, in: container, layout: .toolbarAndStatus)
        let window = RenderProbe.present(container, size: size)
        defer { window.close() }
        container.layoutSubtreeIfNeeded()
        terminal.frame = area.bounds
        terminal.autoresizingMask = [.width, .height]
        area.addSubview(terminal)
        let original = terminal.terminalDimensions
        let reader = ReadingView(frame: .zero)
        reader.install(in: container, terminalArea: area, topBar: chrome.top)
        window.setContentSize(NSSize(width: 940, height: 900))
        container.layoutSubtreeIfNeeded()
        XCTAssertEqual(terminal.terminalDimensions, original)
        window.setContentSize(size)
        container.layoutSubtreeIfNeeded()
        let prompts = ["Dessine un paysage de montagne au lever du soleil.",
                       "Anime le passage du jour à la nuit et résume les formats.",
                       "Vérifie le fondu sur les dernières images."]
        let answers = [
            "**La lumière du matin** découpe les crêtes en quatre plans.\n\n![Aube](<Soleil levant.png>)",
            "## Du matin au crépuscule\nLe soleil disparaît derrière le relief et les étoiles apparaissent.\n\n[Film](Crépuscule.mp4)\n\n| Export | Format | Usage |\n| --- | --- | --- |\n| **Aube** | PNG | Couverture |\n| Crépuscule | H.264 | Boucle de 4 s |"
        ]
        let turns = prompts.enumerated().map { index, prompt -> ReadingTurn in
            var turn = ReadingTurn(id: UInt64(index), prompt: prompt, directory: folder.path, actions: index + 2)
            if index < answers.count { turn.publish(answers[index]) }
            return turn
        }
        let marker = codex ? "›" : "❯"
        var lines = ["\u{1B}[36m\(name)   ·   Paysages\u{1B}[0m", ""]
        for (index, prompt) in prompts.enumerated() {
            lines += ["\(marker) \(prompt)", "", "  \u{1B}[32m●\u{1B}[0m Read scene.json", "  \u{1B}[32m●\u{1B}[0m Render frame", ""]
            if index < answers.count { lines += answers[index].components(separatedBy: "\n") + [""] }
        }
        lines.append("\u{1B}[36m  ●  Vérification des images…\u{1B}[0m")
        terminal.feed(text: lines.joined(separator: "\r\n"))
        reader.prompt.string = "Ajoute une seconde de pause à la fin."
        reader.display(turns, codex: codex, hasOlder: false)
        reader.status(working: true, activity: "Vérification des dernières images", inserted: false)
        for card in reader.cards { await card.loading?.value }
        XCTAssertEqual(reader.cards.count, 2)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(terminal.visibleRowsText(0..<terminal.terminalDimensions.rows).joined().contains("Paysages"))
        XCTAssertEqual(terminal.frame.width, size.width - 28, accuracy: 1)
        try await Task.sleep(nanoseconds: 300_000_000)
        try RenderProbe.snapshot(window, to: "\(out)/reading-\(name.lowercased()).png")
    }
}

extension RenderProbeTests {
    @MainActor
    func testRenderConversationDrawer() async throws {
        let out = try folderOrSkip()
        let folder = URL(fileURLWithPath: "/tmp").appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = try ReplyFixtures.landscape(night: false, at: folder.appendingPathComponent("Aube.png"))
        _ = try ReplyFixtures.landscape(night: true, at: folder.appendingPathComponent("Crépuscule.png"))
        let prompts = ["Propose une palette.", "Dessine les montagnes au lever du soleil.",
                       "Et le même paysage à la tombée de la nuit ?"]
        let answers = [
            "Un dégradé de tons chauds, du corail au violet.",
            "**À l’aube**, la lumière découpe les crêtes en quatre plans.\n\n![Aube](Aube.png)",
            "J’ai gardé le relief et remplacé le soleil par la lune.\n\n![Nuit](Crépuscule.png)"
        ]
        let turns = prompts.enumerated().map { index, prompt in
            var turn = ReadingTurn(id: UInt64(index), prompt: prompt, directory: folder.path, actions: index + 1)
            turn.publish(answers[index])
            return turn
        }
        let drawer = ReplyDrawerView(frame: .zero)
        let window = RenderProbe.present(drawer, size: NSSize(width: 380, height: 720))
        defer { window.close() }
        drawer.display(turns, codex: true, hasOlder: false)
        for card in drawer.cards { await card.loading?.value }
        try await Task.sleep(nanoseconds: 300_000_000)
        let document = try XCTUnwrap(drawer.scroll.documentView)
        let visible = drawer.scroll.contentView.bounds
        let rows = drawer.stack.arrangedSubviews.map { $0.convert($0.bounds, to: document) }
        XCTAssertEqual(rows.filter { visible.intersects($0) }.count, 2)
        XCTAssertEqual(visible.maxY, document.frame.height, accuracy: 1)
        try RenderProbe.snapshot(window, to: "\(out)/conversation-drawer.png")
    }
}
