import AppKit
import XCTest
@testable import Opus
import OpusArtifactsKit

final class AttachmentTests: XCTestCase {
    private func fixture(_ name: String) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder.appendingPathComponent(name)
    }

    private func png() throws -> Data {
        let space = CGColorSpaceCreateDeviceRGB()
        let context = try XCTUnwrap(CGContext(data: nil, width: 256, height: 128, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try XCTUnwrap(context.makeImage())
        return try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
    }

    func testFinderURLsWinOverIconsAndDisplayNames() {
        let files = ["a.pdf", "b.jpg"].map { URL(fileURLWithPath: "/tmp/" + $0) }
        func icon() -> Data? {
            XCTFail("Unnecessary clipboard conversion")
            return nil
        }
        guard case .files(let urls) = AttachmentInput.resolve(files: files, image: icon(), text: "a.pdf")
        else { return XCTFail("Missing files") }
        XCTAssertEqual(urls, files)
    }

    func testRawImageWinsOverTextAndPlainPasteStillWorks() {
        guard case .image(let bytes) = AttachmentInput.resolve(files: [], image: Data([42]), text: "Caption")
        else { return XCTFail("Missing screenshot") }
        XCTAssertEqual(bytes, Data([42]))
        guard case .text(let value) = AttachmentInput.resolve(files: nil, image: nil, text: "a\nb")
        else { return XCTFail("Missing text") }
        XCTAssertEqual(value, "a\nb")
        XCTAssertNil(AttachmentInput.resolve(files: nil, image: nil, text: ""))
    }

    func testScreenshotSavesFullResolutionPNGAndRemovingItCleansUp() async throws {
        var item: Attachment? = try await Attachment.prepare(.screenshot(png()))
        let path = try XCTUnwrap(item?.url)
        XCTAssertTrue(path.lastPathComponent.hasPrefix("Screenshot-"))
        XCTAssertEqual(path.pathExtension, "png")
        XCTAssertEqual(item?.thumbnail?.width, 144)
        XCTAssertEqual(item?.subtitle, "256 × 128")
        XCTAssertEqual(NSBitmapImageRep(data: try Data(contentsOf: path))?.pixelsWide, 256)
        item = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
    }

    func testInvalidClipboardImageCannotBeInserted() async {
        do {
            _ = try await Attachment.prepare(.screenshot(Data([0])))
            XCTFail("Expected decoding to fail")
        } catch { }
    }

    func testUnsafeImageNameGetsReadableCopyAndKeepsOriginalForPreview() async throws {
        let url = try fixture("photo's \"first\" take.png")
        let data = try png()
        try data.write(to: url)
        let item = try await Attachment.prepare(.file(url))
        XCTAssertEqual(item.url, url)
        let copy = try XCTUnwrap(item.imageURL)
        XCTAssertNotEqual(copy, url)
        XCTAssertEqual(try Data(contentsOf: copy), data)
        XCTAssertEqual(Attachment.pastes([item], codex: false, template: nil), [copy.path])
        XCTAssertEqual(Attachment.pastes([item], codex: true, template: "{clipboard}"), [copy.absoluteString])
    }

    func testTIFFBecomesPNGForBothCLIs() async throws {
        let url = try fixture("photo.tiff")
        let image = try XCTUnwrap(NSBitmapImageRep(data: png()))
        try XCTUnwrap(image.tiffRepresentation).write(to: url)
        let item = try await Attachment.prepare(.file(url))
        XCTAssertEqual(item.imageURL?.pathExtension, "png")
        XCTAssertEqual(item.url, url)
        let raw = try await Attachment.prepare(.screenshot(Data(contentsOf: url)))
        XCTAssertEqual(raw.imageURL?.pathExtension, "png")
    }

    func testMixedPasteGivesEachImageItsOwnBracketPairAndNoSubmit() {
        let url = URL(fileURLWithPath: "/tmp/first.png")
        let other = URL(fileURLWithPath: "/tmp/second.jpg")
        let document = URL(fileURLWithPath: "/tmp/a \"quote\" and a newline\n.pdf")
        let items = [Attachment(url: url, subtitle: "", imageURL: url),
                     Attachment(url: document, subtitle: ""),
                     Attachment(url: other, subtitle: "", imageURL: other)]
        for codex in [true, false] {
            let chunks = Attachment.pastes(items, codex: codex, template: nil)
            let photos = codex ? [url.absoluteString, other.absoluteString] : [url.path, " ", other.path]
            XCTAssertEqual(chunks, photos + [#" File "/tmp/a \"quote\" and a newline\n.pdf" "#])
            let bytes = chunks.flatMap { TerminalContainerView.bracketedPaste($0, enabled: true) }
            XCTAssertFalse(bytes.contains(13))
            XCTAssertEqual(String(decoding: bytes, as: UTF8.self).components(separatedBy: "\u{1b}[201~").count,
                           chunks.count + 1)
        }
    }

    func testSendTemplateWrapsReferencesOnlyOnce() {
        let url = URL(fileURLWithPath: "/tmp/photo.png")
        let item = Attachment(url: url, subtitle: "", imageURL: url)
        XCTAssertEqual(Attachment.pastes([item], codex: true, template: "Inspect {clipboard}"),
                       [url.absoluteString, #" Inspect Image "/tmp/photo.png" "#])
        XCTAssertEqual(Attachment.pastes([item], codex: false, template: ""), [url.path])
    }

    func testPDFCountsPagesWithoutSpotlight() async throws {
        let url = try fixture("First draft.pdf")
        var rect = CGRect(x: 0, y: 0, width: 100, height: 100)
        let pdf = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &rect, nil))
        for _ in 0..<2 { pdf.beginPDFPage(nil); pdf.endPDFPage() }
        pdf.closePDF()
        let item = try await Attachment.prepare(.file(url))
        XCTAssertEqual(item.subtitle, "PDF · 2 pages")
        XCTAssertNil(item.imageURL)
        XCTAssertEqual(item.reference, "File " + Attachment.quote(url.path))
    }

    func testSampleTimesCoverTheClipWithBoundedCost() {
        XCTAssertEqual(Attachment.sampleTimes(seconds: 0.1), [0])
        XCTAssertEqual(Attachment.sampleTimes(seconds: .nan), [0])
        let times = Attachment.sampleTimes(seconds: 3600)
        XCTAssertEqual(times.count, 6)
        XCTAssertEqual(times.first, 0)
        XCTAssertEqual(times.last, 3420)
        XCTAssertEqual(Attachment.duration(64.2), "1:04")
        XCTAssertEqual(Attachment.duration(.infinity), "Unknown duration")
    }

    func testUnsupportedVideoFallsBackToPath() async throws {
        let url = try fixture("bad.mov")
        try Data([0]).write(to: url)
        let item = try await Attachment.prepare(.file(url))
        XCTAssertNil(item.imageURL)
        XCTAssertNil(item.thumbnail)
        XCTAssertTrue(item.reference.contains("preview unavailable"))
        XCTAssertTrue(item.reference.contains(url.path))
    }

    func testFramesUseActualTimestampsAndSkipIndividualDecodeFailures() async throws {
        let url = try fixture("first take.mov")
        let image = try XCTUnwrap(NSBitmapImageRep(data: png())?.cgImage)
        let item = await Attachment.sampledMovie(url, seconds: 5, metadata: ["0:05", "30 fps", "no audio"]) { time in
            if time > 4 { throw CocoaError(.fileReadCorruptFile) }
            return (image, time + 0.02)
        }
        XCTAssertEqual(item.subtitle, "0:05 · 5 frames")
        XCTAssertNotNil(item.thumbnail)
        let folder = try XCTUnwrap(item.storage?.folder)
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertEqual(files.count, 5)
        XCTAssertTrue(files.contains("01-0.02s.jpg"))
        for file in files {
            XCTAssertTrue(item.reference.contains(file))
            let data = try Data(contentsOf: folder.appendingPathComponent(file))
            XCTAssertEqual(Array(data.prefix(2)), [0xff, 0xd8])
        }
        XCTAssertTrue(item.reference.contains("30 fps, no audio"))
        XCTAssertTrue(item.reference.contains(folder.path))
        XCTAssertEqual(Attachment.pastes([item], codex: true, template: nil), [" " + item.reference + " "])
    }

    func testNoVideoDecoderStillReturnsMetadata() async throws {
        let url = try fixture("clip.mov")
        let item = await Attachment.sampledMovie(url, seconds: 4, metadata: ["0:04", "audio track"]) { _ in
            throw CocoaError(.fileReadCorruptFile)
        }
        XCTAssertNil(item.storage)
        XCTAssertTrue(item.subtitle.contains("Path only"))
        XCTAssertTrue(item.reference.contains("audio track"))
        XCTAssertFalse(item.reference.contains(".jpg"))
    }

    func testCommandClickUnderstandsPastedFileReferences() {
        let path = "/tmp/it's a \"draft\".pdf"
        let url = URL(fileURLWithPath: path)
        for text in [Attachment.quote(path), OpusPreferences.shellSingleQuoted(path), url.absoluteString,
                     path.replacingOccurrences(of: " ", with: "\\ ")] {
            let result = PathDetector.resolve(rows: [text], clickRow: 0, clickColumn: 8, cwd: "/tmp", exists: { $0 == path })
            XCTAssertEqual(result?.path, path, text)
        }
        let name = "it's.png"
        XCTAssertEqual(PathDetector.resolve(rows: [name], clickRow: 0, clickColumn: 1, cwd: "/tmp",
                                            exists: { $0 == "/tmp/" + name })?.path, "/tmp/" + name)
    }

    func testClickUsesTheSameWorkspaceAsTheDelegatedCommand() {
        let launch = CodexLaunch.bridge(directory: "/tmp/sub folder", write: false)
        let cwd = launch.launchDirectory(default: "/tmp")
        XCTAssertTrue(launch.command(directory: "/tmp").contains(OpusPreferences.shellSingleQuoted(cwd)))
        XCTAssertEqual(PathDetector.resolve(rows: ["clip.mov"], clickRow: 0, clickColumn: 1, cwd: cwd,
                                            exists: { $0 == "/tmp/sub folder/clip.mov" })?.path, cwd + "/clip.mov")
    }

    func testHeldReturnDoesNotSend() {
        var key = AttachmentReturn()
        XCTAssertEqual(key.action(pending: true, repeating: false), .insert)
        XCTAssertEqual(key.action(pending: false, repeating: true), .consume)
        XCTAssertEqual(key.action(pending: false, repeating: false), .pass)
        XCTAssertEqual(key.action(pending: false, repeating: true), .pass)
    }

    @MainActor
    func testRemovingQueuedAndProcessingItemsCannotRestoreThem() async throws {
        let draft = AttachmentDraft()
        draft.add([.screenshot(try png()), .screenshot(Data())], template: "Inspect")
        let ids = draft.entries.map(\.id)
        XCTAssertNil(draft.takePastes(codex: false))
        draft.remove(ids[1])
        draft.remove(ids[0])
        await Task.yield()
        XCTAssertTrue(draft.entries.isEmpty)
        XCTAssertNil(draft.template)
    }

    @MainActor
    func testFileDeletedAfterPreparationBlocksOnlyItsOwnPane() async throws {
        let url = try fixture("notes.txt")
        try Data("test".utf8).write(to: url)
        let left = AttachmentDraft()
        let right = AttachmentDraft()
        left.add([.file(url)], template: nil)
        right.add([.file(url.deletingLastPathComponent())], template: nil)
        for _ in 0..<200 where !left.ready || !right.ready { try await Task.sleep(nanoseconds: 10_000_000) }
        try FileManager.default.removeItem(at: url)
        XCTAssertNil(left.takePastes(codex: false))
        XCTAssertEqual(left.entries.first?.failed, true)
        XCTAssertNotNil(right.takePastes(codex: true))
    }

    func testCardPreviewRemovalAndInsertionAreSeparateActions() throws {
        let shelf = AttachmentShelf(frame: NSRect(x: 0, y: 0, width: 420, height: AttachmentShelf.height))
        let url = URL(fileURLWithPath: "/tmp/file.pdf")
        let entry = AttachmentDraft.Entry(name: "file.pdf", item: Attachment(url: url, subtitle: "PDF · 1 page"))
        var preview: URL?
        var removed: UUID?
        var inserted = false
        shelf.onPreview = { preview = $0 }
        shelf.onRemove = { removed = $0 }
        shelf.onInsert = { inserted = true }
        shelf.display([entry])
        shelf.layoutSubtreeIfNeeded()
        func buttons(_ view: NSView) -> [NSButton] {
            view.subviews.compactMap { $0 as? NSButton } + view.subviews.flatMap(buttons)
        }
        let controls = buttons(shelf)
        try XCTUnwrap(controls.first { $0.toolTip?.contains(url.path) == true }).performClick(nil)
        XCTAssertEqual(preview, url)
        XCTAssertNil(removed)
        try XCTUnwrap(controls.first { $0.toolTip == "Remove from prompt" }).performClick(nil)
        XCTAssertEqual(removed, entry.id)
        XCTAssertFalse(inserted)
        try XCTUnwrap(controls.first { $0.attributedTitle.string.contains("Insert") }).performClick(nil)
        XCTAssertTrue(inserted)
    }

    @MainActor
    func testDraftCanBeInsertedOnlyOnceAndSurvivesUntilCLIReadsIt() async throws {
        let draft = AttachmentDraft()
        draft.add([.screenshot(try png())], template: nil)
        for _ in 0..<200 where !draft.ready { try await Task.sleep(nanoseconds: 10_000_000) }
        let url = try XCTUnwrap(draft.entries.first?.item?.url)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        XCTAssertEqual(draft.takePastes(codex: true), [url.absoluteString])
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertNil(draft.takePastes(codex: true))
    }

    func testShelfReservesSpaceOnlyWhileVisibleInBothLayouts() {
        for layout in ChromeLayout.allCases {
            let container = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 500))
            let shelf = AttachmentShelf(frame: .zero)
            let views = ChromeViews(top: ChromeBar(edge: .minY), bottom: ChromeBar(edge: .maxY),
                                    tabs: ChromeTabStrip(frame: .zero), buttons: ChromeButtonBar(frame: .zero),
                                    status: ChromeStatusView(frame: .zero), terminal: NSView(), shelf: shelf)
            _ = ChromeArrangement.arrange(views, in: container, layout: layout)
            let height = shelf.heightAnchor.constraint(equalToConstant: 0)
            height.isActive = true
            for value in [0, AttachmentShelf.height, 0] {
                height.constant = value
                container.layoutSubtreeIfNeeded()
                XCTAssertEqual(views.terminal.frame.minY, views.bottom.frame.maxY + ChromeArrangement.gap + value)
                XCTAssertEqual(shelf.frame.width, views.terminal.frame.width)
            }
        }
    }
}
