import AppKit
import XCTest
import OpusArtifactsKit
@testable import Opus

@MainActor
final class FilePreviewTests: XCTestCase {
    private final class Host: NSPanel {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { false }
        // The sandbox can order windows in with no NSScreen or active Space.
        var onSpace = true
        override var isOnActiveSpace: Bool { onSpace }
        var focusRequests = 0
        override func makeKey() {
            focusRequests += 1
            super.makeKey()
        }
    }

    private func withHost(_ run: (Host, NSView, URL) throws -> Void) throws {
        _ = NSApplication.shared
        let image = URL(fileURLWithPath: RenderProbe.image(named: UUID().uuidString + ".png",
                                                           in: NSTemporaryDirectory(), hue: 0.3))
        defer { try? FileManager.default.removeItem(at: image) }
        let host = Host(contentRect: NSRect(x: 80, y: 120, width: 360, height: 240),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        host.isReleasedWhenClosed = false
        host.level = .floating
        host.collectionBehavior = FilePreview.behavior(for: .canJoinAllSpaces)
        host.orderFrontRegardless()
        defer {
            FilePreview.dismiss(in: host)
            host.close()
        }
        try run(host, XCTUnwrap(host.contentView), image)
    }

    func testOneImageOneChildAndOneReturnToOwner() throws {
        try withHost { host, view, image in
            var restored = 0
            FilePreview.present(image, from: view) { restored += 1 }
            let preview = try XCTUnwrap(FilePreview.owned(by: view))
            FilePreview.present(image, from: view) { XCTFail("Duplicate replaced the opener") }
            XCTAssertEqual(host.childWindows, [preview])
            XCTAssertTrue(preview.styleMask.contains(.nonactivatingPanel))
            XCTAssertTrue(preview.collectionBehavior.contains(host.collectionBehavior))
            XCTAssertTrue((preview.contentView as? ImageZoomView)?.documentView is NSImageView)
            XCTAssertTrue(preview.isVisible)
            let before = host.focusRequests
            if !NSScreen.screens.isEmpty { XCTAssertTrue(preview.isKeyWindow) }
            preview.performClose(nil)
            XCTAssertNil(FilePreview.current)
            preview.close()
            XCTAssertNil(FilePreview.current)
            XCTAssertFalse(preview.isVisible)
            XCTAssertFalse(preview.isKeyWindow)
            XCTAssertNil(preview.parent)
            XCTAssertEqual(restored, 1)
            XCTAssertGreaterThan(host.focusRequests, before)
            if !NSScreen.screens.isEmpty { XCTAssertTrue(host.isKeyWindow) }
        }
    }

    func testImageKeysAndSteppingToAnotherFileResetZoom() throws {
        try withHost { _, view, image in
            let other = URL(fileURLWithPath: RenderProbe.image(named: UUID().uuidString + ".png",
                                                               in: NSTemporaryDirectory(), hue: 0.6))
            defer { try? FileManager.default.removeItem(at: other) }
            FilePreview.present(image, from: view, navigate: { code in
                guard code == 124 else { return false }
                FilePreview.current?.displayFile(other)
                return true
            }) {}
            let preview = try XCTUnwrap(FilePreview.current)
            @MainActor func key(_ code: UInt16, _ mods: NSEvent.ModifierFlags, text: String = "?") throws {
                let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods,
                    timestamp: 0, windowNumber: preview.windowNumber, context: nil, characters: text,
                    charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
                preview.sendEvent(event)
            }
            // Without a screen, AppKit constrains the panel to a zero-height content area.
            let size = NSSize(width: 480, height: 320)
            preview.contentView?.setFrameSize(size)
            let first = try XCTUnwrap(preview.contentView as? ImageZoomView)
            for (plus, minus, mods): (UInt16, UInt16, NSEvent.ModifierFlags) in [
                (24, 27, .command), (69, 78, .numericPad), (69, 78, [.numericPad, .command])
            ] {
                try key(plus, mods)
                XCTAssertGreaterThan(first.magnification, first.minMagnification)
                try key(minus, mods)
                XCTAssertEqual(first.magnification, first.minMagnification, accuracy: 0.00001)
            }
            try key(24, .command)
            try key(29, .command)
            XCTAssertEqual(first.magnification, first.minMagnification, accuracy: 0.00001)
            try key(24, .command)
            try key(124, [])
            let next = try XCTUnwrap(preview.contentView as? ImageZoomView)
            next.setFrameSize(size)
            XCTAssertEqual(preview.url, other)
            XCTAssertFalse(first === next)
            XCTAssertEqual(next.magnification, next.minMagnification, accuracy: 0.00001)
            try key(13, .command, text: "w")
            XCTAssertNil(FilePreview.current)
        }
    }

    func testReplacingOwnerAndHidingHostInvalidateOldClose() throws {
        try withHost { host, view, image in
            let other = NSView(frame: view.bounds)
            view.addSubview(other)
            FilePreview.present(image, from: view) { XCTFail("Stale focus restoration") }
            let old = try XCTUnwrap(FilePreview.current)
            FilePreview.present(image, from: other) { XCTFail("Hidden host was restored") }
            let replacement = try XCTUnwrap(FilePreview.owned(by: other))
            old.close()
            XCTAssertNil(FilePreview.owned(by: view))
            XCTAssertFalse(old.isVisible)
            XCTAssertEqual(host.childWindows, [replacement])
            FilePreview.dismiss(in: host)
            XCTAssertNil(FilePreview.current)
            XCTAssertFalse(replacement.isVisible)
            host.onSpace = false
            FilePreview.present(image, from: view) {}
            XCTAssertNil(FilePreview.current)
            host.onSpace = true
            host.orderOut(nil)
            FilePreview.present(image, from: view) {}
            XCTAssertNil(FilePreview.current)
        }
    }

    func testSpaceAndEscapeCloseBeforeKeysReachTheHost() throws {
        try withHost { host, view, image in
            for key: UInt16 in [49, 53] {
                var restored = false
                FilePreview.present(image, from: view) { restored = true }
                let preview = try XCTUnwrap(FilePreview.current)
                let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                    timestamp: 0, windowNumber: preview.windowNumber, context: nil, characters: " ",
                    charactersIgnoringModifiers: " ", isARepeat: false, keyCode: key))
                preview.sendEvent(event)
                XCTAssertNil(FilePreview.current)
                XCTAssertTrue(restored)
                XCTAssertTrue(host.isVisible)
            }
        }
    }

    func testClosingOnAnotherSpaceCannotBringBackTheHost() throws {
        try withHost { host, view, image in
            FilePreview.present(image, from: view) { XCTFail("Off-Space window took focus") }
            let preview = try XCTUnwrap(FilePreview.current)
            host.onSpace = false
            let before = host.focusRequests
            preview.close()
            XCTAssertFalse(preview.isVisible)
            XCTAssertNil(FilePreview.current)
            XCTAssertEqual(host.focusRequests, before)
        }
    }

    func testAutoOpenedReplyOnlyPreviewsWhenItsCardIsClicked() throws {
        try withHost { host, view, image in
            let drawer = ReplyDrawerView(frame: view.bounds)
            view.addSubview(drawer)
            var requests = 0
            drawer.onPreview = { [weak drawer] url in
                guard let drawer else { return }
                requests += 1
                FilePreview.present(url, from: drawer) {}
            }
            drawer.show(ReplyPresentation(text: "![Picture](\(image.lastPathComponent))",
                                          cwd: image.deletingLastPathComponent().path))
            XCTAssertNil(FilePreview.current)
            let card = try XCTUnwrap(drawer.cards.first)
            let button = try XCTUnwrap(card.subviews.compactMap { $0 as? NSButton }.first { $0.isTransparent })
            button.performClick(nil)
            XCTAssertEqual(requests, 1)
            XCTAssertEqual(host.childWindows?.count, 1)
            XCTAssertEqual(FilePreview.owned(by: drawer)?.url, image)
        }
    }

    func testArtifactRefreshCannotDismissAnotherSourcesPreview() throws {
        try withHost { host, view, image in
            let drawer = ArtifactsDrawerView(frame: view.bounds)
            view.addSubview(drawer)
            let artifact = Artifact(key: image.path, kind: .image, resolvedPath: image.path, urlString: nil)
            drawer.update(artifacts: [artifact], hasSession: true, hasTranscript: true)
            drawer.select(key: artifact.key)
            let table = try XCTUnwrap(drawer.subviews.compactMap { ($0 as? NSScrollView)?.documentView as? NSTableView }.first)
            XCTAssertTrue(host.makeFirstResponder(table))
            XCTAssertTrue(drawer.handleSpace())
            let preview = try XCTUnwrap(FilePreview.owned(by: drawer))
            drawer.select(key: nil)
            XCTAssertNil(FilePreview.current)
            XCTAssertFalse(preview.isVisible)
            XCTAssertTrue(host.firstResponder === table)

            FilePreview.present(image, from: view) {}
            drawer.select(key: artifact.key)
            drawer.closePreviewIfOpen()
            XCTAssertNotNil(FilePreview.owned(by: view))
        }
    }

    func testOnlyTheDropDownFollowsAllSpaces() {
        let dropDown = FilePreview.behavior(for: .canJoinAllSpaces)
        XCTAssertTrue(dropDown.contains([.fullScreenAuxiliary, .transient, .canJoinAllSpaces, .canJoinAllApplications]))
        XCTAssertTrue(dropDown.intersection([.stationary, .moveToActiveSpace, .managed]).isEmpty)
        let main = FilePreview.behavior(for: .fullScreenPrimary)
        XCTAssertEqual(main, [.fullScreenAuxiliary, .transient])
    }
}
