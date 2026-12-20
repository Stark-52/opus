import AppKit
import XCTest
@testable import Opus

@MainActor
final class ConversationPerformanceTests: XCTestCase {
    func testLongConversation() async throws {
        guard let out = RenderProbe.folder else { throw XCTSkip("OPUS_RENDER_PROBE not set") }
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = try ReplyFixtures.landscape(night: true, at: folder.appendingPathComponent("Night.png"))
        let file = folder.appendingPathComponent("history.jsonl")
        let answer = """
        ## Results

        \(String(repeating: "The **sample** follows the gradient across the valley. Compare the slopes and the light at each point. ", count: 15))

        | Sample | Height | Colour |
        | --- | --- | --- |
        | North | 42 | Blue |
        | East | 64 | Green |

        ```swift
        \(String(repeating: "let height = samples.map { $0.height }\n", count: 12))```

        ![Night](Night.png)
        """
        let encoded = String(decoding: try JSONEncoder().encode(answer), as: UTF8.self)
        func turn(_ n: Int) -> String {
            """
            {"type":"user","message":{"content":"Compare the samples in run \(n)."}}
            {"type":"assistant","message":{"content":[{"type":"text","text":\(encoded)}],"stop_reason":"end_turn"}}

            """
        }
        try Data((1...300).map(turn).joined().utf8).write(to: file)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        var history = ReadingHistory(codex: false, directory: folder.path)
        let drawer = ReplyDrawerView(frame: .zero)
        let window = RenderProbe.present(drawer, size: NSSize(width: 380, height: 720))
        defer { window.close() }
        func measureUpdate(_ name: String, request: ReadingHistory.Request = .latest) throws {
            let start = CACurrentMediaTime()
            try history.read(file, request: request, working: false)
            let read = CACurrentMediaTime()
            drawer.present(history)
            let end = CACurrentMediaTime()
            let cards = drawer.cards.count
            let walk = CACurrentMediaTime()
            XCTAssertEqual(cards, history.turns.count)
            print("conversation \(name) \(cards) " + [read - start, end - read, walk - end].map {
                String(format: "%.2f", $0 * 1000)
            }.joined(separator: " "))
        }
        print("conversation phase cards read_ms display_ms cards_ms")
        try measureUpdate("open")
        for n in 301...348 {
            try handle.write(contentsOf: Data(turn(n).utf8))
            try autoreleasepool { try measureUpdate("append") }
            await Task.yield()
        }
        for card in drawer.cards { await card.loading?.value }
        try await Task.sleep(nanoseconds: 300_000_000)
        try RenderProbe.snapshot(window, to: "\(out)/long-conversation.png")
        let document = try XCTUnwrap(drawer.scroll.documentView)
        for page in 1...8 {
            document.scroll(NSPoint(x: 0, y: 8))
            NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: drawer.scroll)
            let row = try XCTUnwrap(drawer.stack.arrangedSubviews.first)
            let clip = drawer.scroll.contentView
            let top = row.convert(row.bounds, to: document).minY - clip.bounds.minY
            try autoreleasepool { try measureUpdate("older", request: .older) }
            await Task.yield()
            if page == 8 {
                for card in drawer.cards { await card.loading?.value }
                drawer.layoutSubtreeIfNeeded()
            }
            XCTAssertEqual(row.convert(row.bounds, to: document).minY - clip.bounds.minY, top, accuracy: 1)
        }
    }
}
