import AppKit
import XCTest
@testable import Opus
import OpusArtifactsKit

final class ReplyMediaTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: folder)
    }

    @discardableResult
    private func create(_ name: String) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("fixture".utf8).write(to: url)
        return url
    }

    private func cards(_ text: String) -> [ReplyMedia] {
        ReplyPresentation(text: text, cwd: folder.path).rows.compactMap {
            if case .media(let file) = $0 { return file }
            return nil
        }
    }

    func testMediaReferencesResolveAgainstTheSession() throws {
        let image = try create("folder/A view (2).png")
        let movie = try create("demo.mp4")
        let pdf = try create("A draft.pdf")
        let doc = try create("notes.docx")
        for text in ["![View](<folder/A view (2).png>)", "[open](folder/A%20view%20(2).png)",
                     "`folder/A view (2).png`", image.absoluteString, image.path] {
            XCTAssertEqual(cards(text).map(\.url.lastPathComponent), [image.lastPathComponent], text)
        }
        let items = cards("Film \(movie.path), [draft](\(pdf.absoluteString)) and \(doc.lastPathComponent).")
        XCTAssertEqual(items.map(\.kind), [.video, .pdf, .document])
    }

    func testHiddenPrivateAndIndirectPathsAreExcluded() throws {
        for name in [".internal/notes.txt", "credentials.txt", "private_key.pdf", ".hidden.png"] {
            let target = try create(name)
            XCTAssertTrue(cards(target.path).isEmpty)
            let alias = folder.appendingPathComponent(UUID().uuidString + ".png")
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
            XCTAssertTrue(cards(alias.path).isEmpty)
            XCTAssertNil(ArtifactClassifier.classify(.init(payload: .path(alias.path), cwd: folder.path)))
        }
    }

    func testRemoteReferencesAndCodeNeverBecomeCards() throws {
        let photo = try create("photo.png")
        let text = """
        ![photo.png](https://example.org/photo.png)
        https://example.org\(photo.path) file://example.org\(photo.path)
        [remote](//example.org/photo.png)
        ```sh
        open photo.png
        ```
        """
        XCTAssertTrue(cards(text).isEmpty)
        XCTAssertTrue(cards("absent.pdf").isEmpty)
        XCTAssertTrue(cards(try create("code.swift").path).isEmpty)
    }

    func testRepetitionKeepsCopySourceAndInlineProse() throws {
        let file = try create("photo.png")
        let text = "Keep [this image](\(file.path)) here.\n\n![again](photo.png)"
        let display = ReplyPresentation(text: text, cwd: folder.path)
        XCTAssertEqual(display.blocks, ReplyMarkdown.blocks(text))
        XCTAssertEqual(display.rows.count, 2)
        guard case .text(let block, 0) = display.rows.first else { return XCTFail() }
        XCTAssertEqual(block.items, ["Keep this image here."])
        XCTAssertEqual(cards(text).count, 1)
    }

    func testTableWithoutOutsidePipesKeepsPipesInCodeAndEscapedCells() throws {
        let table = try XCTUnwrap(ReplyMarkdown.blocks("A | B\n:---|---:\n`a | b` | x \\| y").first)
        XCTAssertEqual(table.kind, .table)
        XCTAssertEqual(ReplyMarkdown.tableCells(table.items), [["A", "B"], ["`a | b`", "x | y"]])
    }

    func testMixedListKeepsItsOwnMarkers() {
        let list = ReplyMarkdown.blocks("1. One\n  - Detail\n2. Two")[0]
        XCTAssertEqual(ReplyRendering.text(for: list).string, "1.\tOne\n◦\tDetail\n2.\tTwo")
    }

    func testImageAndPDFThumbnailsAndCache() async throws {
        let url = folder.appendingPathComponent("day.png")
        let day = try ReplyFixtures.landscape(night: false, at: url)
        let file = try XCTUnwrap(cards("day.png").first)
        let first = await ReplyThumbnail.load(file)
        XCTAssertEqual(first?.image?.width, 960)
        let again = await ReplyThumbnail.load(file)
        XCTAssertTrue(first === again)
        _ = try ReplyFixtures.landscape(night: true, at: url)
        let changed = try XCTUnwrap(cards("day.png").first)
        let second = await ReplyThumbnail.load(changed)
        XCTAssertFalse(first === second)
        try ReplyFixtures.pdf(at: folder.appendingPathComponent("pages.pdf"), image: day)
        let pdf = try XCTUnwrap(cards("pages.pdf").first)
        let page = await ReplyThumbnail.load(pdf)
        XCTAssertEqual(page?.detail, "2 pages")
        XCTAssertNotNil(page?.image)
    }

    func testCompletedCodexReplySurvivesCommentaryToolsAndAbort() {
        var cursor = CodexRollout()
        func append(_ text: String) { cursor.append(Data((text + "\n").utf8)) }
        append(#"{"type":"session_meta","payload":{"cwd":"/tmp/one"}}"#)
        append(#"{"type":"event_msg","payload":{"type":"task_started","turn_id":"one"}}"#)
        append(#"{"type":"event_msg","payload":{"type":"task_complete","last_agent_message":"First"}}"#)
        append(#"{"type":"turn_context","payload":{"cwd":"/tmp/two"}}"#)
        append(#"{"type":"event_msg","payload":{"type":"task_started","turn_id":"two"}}"#)
        append(#"{"type":"event_msg","payload":{"type":"agent_message","phase":"commentary","message":"Working"}}"#)
        append(#"{"type":"response_item","payload":{"type":"function_call","name":"exec_command"}}"#)
        XCTAssertEqual(cursor.latestReply, "First")
        XCTAssertEqual(cursor.replyDirectory, "/tmp/one")
        append(#"{"type":"event_msg","payload":{"type":"turn_aborted"}}"#)
        XCTAssertEqual(cursor.latestReply, "First")
        append(#"{"type":"event_msg","payload":{"type":"task_started","turn_id":"three"}}"#)
        append(#"{"type":"event_msg","payload":{"type":"agent_message","phase":"final_answer","message":"Done"}}"#)
        XCTAssertEqual(cursor.latestReply, "First")
        append(#"{"type":"event_msg","payload":{"type":"task_complete"}}"#)
        XCTAssertEqual(cursor.latestReply, "Done")
        XCTAssertEqual(cursor.replyDirectory, "/tmp/two")
    }

    func testClaudeDirectoryBelongsToTheDisplayedReply() {
        let transcript = """
        {"type":"assistant","cwd":"/tmp/one","message":{"content":[{"type":"text","text":"First"}]}}
        {"type":"user","cwd":"/tmp/two","message":{"content":"Next"}}
        {"type":"assistant","cwd":"/tmp/two","message":{"content":[{"type":"tool_use"}]}}
        """
        var directory = ""
        let answer = ReplyReader.lastReply(fromTranscriptTail: Data(transcript.utf8)) { directory = $0 }
        XCTAssertEqual(answer, "First")
        XCTAssertEqual(directory, "/tmp/one")
    }

    func testPendingCallIsRecheckedWhenTheFileAppears() throws {
        var parser = CodexArtifactExtractor(cwd: folder.path)
        let call = #"{"type":"response_item","payload":{"type":"function_call","call_id":"job","name":"exec_command","arguments":"{\"cmd\":\"touch result.pdf\"}"}}"#
        let output = #"{"type":"response_item","payload":{"type":"function_call_output","call_id":"job","output":"ignored.txt"}}"#
        let initial = parser.candidates(fromLine: Data(call.utf8))
        XCTAssertTrue(initial.compactMap { ArtifactClassifier.classify($0) }.isEmpty)
        try create("result.pdf")
        try create("ignored.txt")
        let finished = parser.candidates(fromLine: Data(output.utf8))
        XCTAssertEqual(finished.compactMap { ArtifactClassifier.classify($0)?.displayName }, ["result.pdf"])
    }

    func testCardStaysBetweenParagraphLinesAndSameReplyKeepsItsView() throws {
        try create("view.png")
        let display = ReplyPresentation(text: "Before\n![A](view.png)\nAfter", cwd: folder.path)
        XCTAssertEqual(display.rows.count, 3)
        guard case .media = display.rows[1] else { return XCTFail() }
        let drawer = ReplyDrawerView(frame: .zero)
        drawer.show(display)
        let card = try XCTUnwrap(drawer.mediaViews.first)
        drawer.show(display)
        XCTAssertTrue(drawer.mediaViews.first === card)
        drawer.reply = nil
        XCTAssertTrue(drawer.mediaViews.isEmpty)
    }

    func testRemoteImageAndBareURLRemainClickableLinks() {
        for input in ["![Site](https://example.org/a.png)", "![](https://example.org/a.png)", "https://example.org/a.png"] {
            let text = ReplyRendering.text(for: ReplyBlock(.paragraph, items: [input]))
            XCTAssertFalse(text.string.isEmpty)
            if text.length > 0 {
                XCTAssertEqual((text.attribute(.link, at: 0, effectiveRange: nil) as? URL)?.absoluteString,
                               "https://example.org/a.png")
                XCTAssertNil(text.attribute(.attachment, at: 0, effectiveRange: nil))
            }
        }
    }

    func testCodexArtifactsAcrossIncrementalReads() throws {
        for name in ["folder/one.txt", "folder/two.md", "folder/other.png", "work/out.pdf",
                     "work/a b.csv", "folder/.hidden.png", "folder/body.txt"] { try create(name) }
        let file = try create("output.jsonl")
        let lines = [
            #"{"type":"turn_context","payload":{"cwd":"\#(folder.path)/folder"}}"#,
            #"{"type":"response_item","payload":{"type":"custom_tool_call","name":"apply_patch","input":"*** Begin Patch\n*** Add File: one.txt\n+body.txt\n*** Update File: two.md\n*** End Patch"}}"#,
            #"{"type":"response_item","payload":{"type":"function_call","name":"exec_command","arguments":"{\"cmd\":\"cat out.pdf 'a b.csv'\",\"workdir\":\"../work\"}"}}"#,
            #"{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"![view](other.png) .hidden.png https://example.org"}]}}"#
        ]
        let data = Data((lines.joined(separator: "\n") + "\n").utf8)
        try data.dropLast(10).write(to: file)
        var parser = CodexArtifactExtractor(cwd: "/tmp")
        let first = TranscriptArtifactReader.read(url: file, from: 0, existing: [],
                                                    extract: { parser.candidates(fromLine: $0) })
        XCTAssertEqual(first.artifacts.count, 4)
        try data.write(to: file)
        let next = TranscriptArtifactReader.read(url: file, from: first.offset, existing: first.artifacts,
                                                   extract: { parser.candidates(fromLine: $0) })
        XCTAssertEqual(Set(next.artifacts.map(\.displayName)), ["one.txt", "two.md", "out.pdf", "a b.csv", "other.png", "example.org"])
    }
}
