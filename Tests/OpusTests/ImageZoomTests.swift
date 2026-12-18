import AppKit
import XCTest
@testable import Opus

final class ImageZoomTests: XCTestCase {
    func testCompositeAndSmallImageLimits() {
        let viewport = NSSize(width: 800, height: 600)
        let grid = ImageZoom(pixels: NSSize(width: 16000, height: 9000), viewport: viewport)
        XCTAssertEqual(grid.fit, 0.05)
        XCTAssertEqual(grid.clamped(0.01), 0.05)
        XCTAssertEqual(grid.clamped(2), 2)
        XCTAssertEqual(grid.clamped(30), 4)
        XCTAssertEqual(grid.doubleClickScale(backingScale: 2), 0.5)
        XCTAssertEqual(grid.doubleClickScale(backingScale: 1), 1)
        let icon = ImageZoom(pixels: NSSize(width: 100, height: 200), viewport: viewport)
        XCTAssertEqual(icon.fit, 3)
        XCTAssertEqual(icon.maximum, 24)
        XCTAssertEqual(icon.doubleClickScale(backingScale: 2), 7.5)
    }

    func testWheelAndPercentage() {
        for precise in [false, true] {
            let up = ImageZoom.wheelFactor(delta: 1, precise: precise)
            let down = ImageZoom.wheelFactor(delta: -1, precise: precise)
            XCTAssertGreaterThan(up, 1)
            XCTAssertEqual(up * down, 1, accuracy: 0.00001)
            XCTAssertEqual(ImageZoom.wheelFactor(delta: 0, precise: precise), 1)
            XCTAssertLessThan(ImageZoom.wheelFactor(delta: 10000, precise: precise), 3)
        }
        XCTAssertEqual(ImageZoom.percentage(1), "100 %")
        XCTAssertEqual(ImageZoom.percentage(0.16666), "17 %")
        XCTAssertEqual(ImageZoom.percentage(0.001), "< 1 %")
        XCTAssertEqual(ImageZoom.percentage(4), "400 %")
    }

    func testPixelSizeIgnoresPrintResolutionAndFallsBackForVectors() throws {
        let image = NSImage(size: NSSize(width: 80, height: 40))
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 160, pixelsHigh: 80,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        image.addRepresentation(rep)
        XCTAssertEqual(ImageZoom.pixelSize(of: image), NSSize(width: 160, height: 80))
        let vector = NSImage(size: image.size, flipped: false) { _ in true }
        XCTAssertEqual(ImageZoom.pixelSize(of: vector), image.size)
    }
}

@MainActor
final class ImageZoomViewTests: XCTestCase {
    private func withViewer(size: NSSize = NSSize(width: 1600, height: 800),
                            _ run: (ImageZoomView, NSWindow) throws -> Void) rethrows {
        _ = NSApplication.shared
        let image = NSImage(size: size, flipped: false) { _ in true }
        let frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        let view = ImageZoomView(frame: frame, image: image)
        let window = RenderProbe.present(view, size: frame.size)
        defer { window.close() }
        view.layoutSubtreeIfNeeded()
        try run(view, window)
    }

    private func assertCentered(_ view: ImageZoomView, file: StaticString = #filePath, line: UInt = #line) {
        let bounds = view.contentView.bounds
        let frame = view.documentView!.frame
        XCTAssertEqual(bounds.midX, frame.midX, accuracy: 0.01, file: file, line: line)
        XCTAssertEqual(bounds.midY, frame.midY, accuracy: 0.01, file: file, line: line)
    }

    func testFitZoomAndClamp() throws {
        try withViewer { view, _ in
            let picture = try XCTUnwrap(view.documentView as? NSImageView)
            XCTAssertTrue(picture.animates)
            XCTAssertEqual(view.magnification, 0.25, accuracy: 0.00001)
            assertCentered(view)
            view.zoomIn()
            XCTAssertGreaterThan(view.magnification, 0.25)
            assertCentered(view)
            view.zoomOut()
            XCTAssertEqual(view.magnification, 0.25, accuracy: 0.00001)
            for _ in 0..<20 { view.zoomIn() }
            XCTAssertEqual(view.magnification, 4, accuracy: 0.00001)
            view.fit()
            view.zoomOut()
            XCTAssertEqual(view.magnification, 0.25, accuracy: 0.00001)
            assertCentered(view)
        }
    }

    func testResizeFollowsFitAndPreservesAbsoluteZoomUntilClamped() {
        withViewer(size: NSSize(width: 200, height: 300)) { view, window in
            XCTAssertEqual(view.magnification, 1, accuracy: 0.00001)
            assertCentered(view)
            window.setContentSize(NSSize(width: 600, height: 450))
            XCTAssertEqual(view.magnification, 1.5, accuracy: 0.00001)
            assertCentered(view)
            view.zoomIn()
            let scale = view.magnification
            window.setContentSize(NSSize(width: 360, height: 300))
            XCTAssertEqual(view.magnification, scale, accuracy: 0.00001)
            assertCentered(view)
            window.setContentSize(NSSize(width: 480, height: 600))
            XCTAssertEqual(view.magnification, 2, accuracy: 0.00001)
            assertCentered(view)
        }
    }

    func testScrollWheelAndPreciseScrolling() throws {
        try withViewer { view, _ in
            @MainActor func scroll(_ unit: CGScrollEventUnit, flags: CGEventFlags = []) throws {
                let event = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: unit,
                    wheelCount: 1, wheel1: 5, wheel2: 0, wheel3: 0))
                event.flags = flags
                view.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: event)))
            }
            try scroll(.line)
            XCTAssertGreaterThan(view.magnification, view.minMagnification)
            for flag: CGEventFlags in [.maskCommand, .maskAlternate] {
                let scale = view.magnification
                try scroll(.pixel, flags: flag)
                XCTAssertGreaterThan(view.magnification, scale)
            }
            view.fit()
            view.magnification = 1
            let before = view.contentView.bounds
            try scroll(.pixel)
            XCTAssertEqual(view.magnification, 1)
            XCTAssertNotEqual(view.contentView.bounds.origin, before.origin)
        }
    }

    func testHUDTracksNativeChangesAndButtons() throws {
        try withViewer { view, _ in
            let hud = try XCTUnwrap(view.subviews.first { $0.subviews.contains { $0 is NSButton } })
            let buttons = hud.subviews.compactMap { $0 as? NSButton }
            let label = try XCTUnwrap(hud.subviews.compactMap { $0 as? NSTextField }.first)
            let fit = try XCTUnwrap(buttons.first { $0.toolTip == "Ajuster à la fenêtre" })
            let larger = try XCTUnwrap(buttons.first { $0.toolTip == "Zoom avant" })
            XCTAssertEqual(label.stringValue, "25 %")
            XCTAssertFalse(fit.isEnabled)
            view.magnification = 1
            XCTAssertEqual(label.stringValue, "100 %")
            XCTAssertTrue(fit.isEnabled)
            larger.performClick(nil)
            XCTAssertEqual(label.stringValue, "125 %")
            fit.performClick(nil)
            XCTAssertEqual(label.stringValue, "25 %")
            XCTAssertFalse(fit.isEnabled)
        }
    }

    func testLargeCompositeReachesFourPointsPerPixelAndReturnsToFit() {
        withViewer(size: NSSize(width: 16000, height: 9000)) { view, _ in
            XCTAssertEqual(view.magnification, 0.025, accuracy: 0.00001)
            assertCentered(view)
            for _ in 0..<25 { view.zoomIn() }
            XCTAssertEqual(view.magnification, 4, accuracy: 0.00001)
            XCTAssertEqual(view.contentView.bounds.width, 100, accuracy: 0.01)
            view.fit()
            assertCentered(view)
        }
    }

    func testTinyImageFillsWindowAndResizeLowersMaximum() {
        withViewer(size: NSSize(width: 20, height: 15)) { view, window in
            XCTAssertEqual(view.magnification, 20, accuracy: 0.00001)
            view.magnification = view.maxMagnification
            window.setContentSize(NSSize(width: 200, height: 150))
            XCTAssertEqual(view.magnification, 80, accuracy: 0.00001)
            view.fit()
            XCTAssertEqual(view.magnification, 10, accuracy: 0.00001)
            assertCentered(view)
        }
    }

    func testDoubleClickKeepsPointerAnchorAndDragPans() throws {
        try withViewer { view, window in
            let point = NSPoint(x: 120, y: 140)
            @MainActor func mouse(_ type: NSEvent.EventType, _ location: NSPoint, clicks: Int = 1) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                    timestamp: 0, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 1, clickCount: clicks, pressure: 1))
            }
            let clip = view.contentView
            let anchor = clip.convert(point, from: nil)
            let doubleClick = try mouse(.leftMouseDown, point, clicks: 2)
            XCTAssertTrue(view.hitTest(point) === view)
            view.mouseDown(with: doubleClick)
            XCTAssertGreaterThan(view.magnification, view.minMagnification)
            let after = clip.convert(point, from: nil)
            XCTAssertEqual(after.x, anchor.x, accuracy: 1)
            XCTAssertEqual(after.y, anchor.y, accuracy: 1)
            let end = NSPoint(x: 150, y: 160)
            view.mouseDown(with: try mouse(.leftMouseDown, point))
            XCTAssertEqual(clip.documentCursor, .closedHand)
            view.mouseDragged(with: try mouse(.leftMouseDragged, end))
            view.mouseUp(with: try mouse(.leftMouseUp, end))
            XCTAssertEqual(clip.documentCursor, .openHand)
            XCTAssertEqual(clip.convert(end, from: nil).x, anchor.x, accuracy: 1)
            XCTAssertEqual(clip.convert(end, from: nil).y, anchor.y, accuracy: 1)
            let panned = clip.bounds
            view.zoomIn()
            XCTAssertEqual(clip.bounds.midX, panned.midX, accuracy: 1)
            XCTAssertEqual(clip.bounds.midY, panned.midY, accuracy: 1)
            view.mouseDown(with: doubleClick)
            XCTAssertEqual(view.magnification, view.minMagnification, accuracy: 0.00001)
            assertCentered(view)
        }
    }
}
