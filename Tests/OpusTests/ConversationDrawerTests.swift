import AppKit
import XCTest
@testable import Opus

@MainActor
final class ConversationDrawerTests: XCTestCase {
    private func drawer() -> ReplyDrawerView {
        _ = NSApplication.shared
        return ReplyDrawerView(frame: NSRect(x: 0, y: 0, width: 340, height: 300))
    }

    private func fixture(count: Int) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let lines = (1...count).map { n in
            """
            {"type":"user","message":{"content":"Question \(n)"}}
            {"type":"assistant","message":{"content":[{"type":"text","text":"Answer \(n)"}]}}
            """
        }
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    private func descendants<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        view.subviews.flatMap { child in
            (child as? T).map { [$0] } ?? descendants(type, in: child)
        }
    }

    func testCopyTargetsStayWithTheirTurnAndDrawerHasNoComposer() {
        let drawer = drawer()
        var first = ReadingTurn(id: 1, prompt: "One", directory: "/tmp")
        first.publish("Hello\n\nWorld")
        var second = ReadingTurn(id: 2, prompt: "Two", directory: "/tmp")
        second.publish("Next")
        drawer.display([second], codex: true, hasOlder: true)
        drawer.display([first, second], codex: true, hasOlder: false)
        XCTAssertTrue(descendants(ReadingPrompt.self, in: drawer).isEmpty)
        let labels = descendants(NSTextField.self, in: drawer).map(\.stringValue)
        XCTAssertTrue(labels.contains("One") && labels.contains("Two"))
        let copies = drawer.stack.arrangedSubviews.map { row in
            descendants(CopyButton.self, in: row).map { $0.onCopy?().map(\.copyText) ?? [] }
        }
        XCTAssertEqual(copies, [[["Hello", "World"], ["Hello"], ["World"]], [["Next"], ["Next"]]])
    }

    func testFollowsAnswersAndReopensAtBottomAfterPaging() throws {
        let drawer = drawer()
        let url = try fixture(count: 10)
        var history = ReadingHistory(codex: false, directory: "/tmp")
        try history.read(url, working: true, pageSize: 5)
        drawer.present(history)
        let clip = drawer.scroll.contentView
        let doc = try XCTUnwrap(drawer.scroll.documentView)
        XCTAssertGreaterThan(clip.bounds.minY, 20)
        let oldY = clip.bounds.minY
        try history.read(url, working: false)
        drawer.present(history)
        XCTAssertGreaterThan(clip.bounds.minY, oldY)
        XCTAssertEqual(clip.bounds.maxY, doc.frame.height, accuracy: 1)
        var requests = 0
        drawer.onPage = { _ in requests += 1 }
        doc.scroll(NSPoint(x: 0, y: 8))
        NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: drawer.scroll)
        XCTAssertEqual(requests, 1)
        let indicator = try XCTUnwrap(drawer.subviews.compactMap { $0 as? NSTextField }.first {
            $0.stringValue == "Chargement…"
        })
        XCTAssertFalse(indicator.isHidden)
        let height = doc.frame.height
        try history.read(url, request: .older, working: false, pageSize: 5)
        drawer.present(history)
        XCTAssertTrue(indicator.isHidden)
        XCTAssertEqual(clip.bounds.minY, 8 + doc.frame.height - height, accuracy: 1)
        var turns = history.turns
        let y = clip.bounds.minY
        turns.append(ReadingTurn(id: 5000, prompt: "Later", directory: "/tmp"))
        drawer.display(turns, codex: false, hasOlder: false)
        XCTAssertEqual(clip.bounds.minY, y, accuracy: 1)
        drawer.followLatest()
        XCTAssertEqual(clip.bounds.maxY, doc.frame.height, accuracy: 1)
    }

    func testFollowingFeedTrimsHistoryAndRowsTogether() async throws {
        let drawer = drawer()
        let size = ReadingHistory.pageSize
        let url = try fixture(count: size)
        let source = ReadingFeed(candidates: [url], codex: false, directory: "/tmp")
        drawer.attach(source)
        func refresh(_ request: ReadingHistory.Request) async {
            let loaded = expectation(description: "Applied conversation update")
            source.update(working: false, request: request) { history in
                drawer.present(history)
                loaded.fulfill()
            }
            await fulfillment(of: [loaded], timeout: 5)
        }
        await refresh(.latest)
        let retained = drawer.stack.arrangedSubviews[1]
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"type\":\"user\",\"message\":{\"content\":\"Next\"}}\n".utf8))
        await refresh(drawer.refreshRequest)
        XCTAssertEqual(source.history.turns.count, size)
        XCTAssertEqual(source.history.turns.first?.prompt, "Question 2")
        XCTAssertTrue(drawer.stack.arrangedSubviews.first === retained)
        XCTAssertEqual(drawer.stack.arrangedSubviews.count, size)
        let doc = try XCTUnwrap(drawer.scroll.documentView)
        XCTAssertEqual(drawer.scroll.contentView.bounds.maxY, doc.frame.height, accuracy: 1)
        doc.scroll(NSPoint(x: 0, y: 8))
        NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: drawer.scroll)
        await refresh(.older)
        XCTAssertEqual(source.history.turns.first?.prompt, "Question 1")
        XCTAssertEqual(drawer.stack.arrangedSubviews.count, size + 1)
        drawer.followLatest()
        await refresh(drawer.refreshRequest)
        XCTAssertEqual(source.history.turns.count, size)
        XCTAssertEqual(drawer.stack.arrangedSubviews.count, size)
    }

    func testPagingAtCapacityPreservesVisibleTurnAndReturnsToLatest() throws {
        let size = ReadingHistory.pageSize
        let url = try fixture(count: 6 * size)
        let drawer = drawer()
        let reader = ReadingView(frame: drawer.frame)
        for view in [drawer as ConversationView, reader] {
            var history = ReadingHistory(codex: false, directory: "/tmp")
            try history.read(url, working: false)
            view.present(history)
            let document = try XCTUnwrap(view.scroll.documentView)
            let clip = view.scroll.contentView
            var requests: [ReadingHistory.Request] = []
            view.onPage = { requests.append($0) }
            func scroll(to y: CGFloat) {
                document.scroll(NSPoint(x: 0, y: y))
                NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: view.scroll)
            }
            func page(_ request: ReadingHistory.Request) throws {
                let older = request == .older
                let rows = view.stack.arrangedSubviews
                let row = try XCTUnwrap(older ? rows.first : rows.last)
                scroll(to: older ? 7 : document.frame.height - clip.bounds.height - 7)
                XCTAssertEqual(requests, [request])
                requests.removeAll()
                let top = row.convert(row.bounds, to: clip).minY - clip.bounds.minY
                try history.read(url, request: request, working: false)
                view.present(history)
                XCTAssertTrue(view.stack.arrangedSubviews.contains(row))
                XCTAssertEqual(row.convert(row.bounds, to: clip).minY - clip.bounds.minY, top, accuracy: 1)
                XCTAssertLessThanOrEqual(view.stack.arrangedSubviews.count, 3 * size)
            }
            for _ in 1...5 { try page(.older) }
            XCTAssertFalse(history.hasOlder)
            for _ in 1...3 { try page(.newer) }
            XCTAssertFalse(history.hasNewer)
            scroll(to: document.frame.height - clip.bounds.height)
            XCTAssertEqual(requests, [.latest])
            try history.read(url, request: view.refreshRequest, working: false)
            view.present(history)
            XCTAssertEqual(view.stack.arrangedSubviews.count, size)
            XCTAssertEqual(clip.bounds.maxY, document.frame.height, accuracy: 1)
        }
    }

    func testEvictionReleasesRowAndCancelsMedia() throws {
        let drawer = drawer()
        let image = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        _ = try ReplyFixtures.landscape(night: true, at: image)
        defer { try? FileManager.default.removeItem(at: image) }
        weak var removed: NSView?
        weak var card: ReplyMediaView?
        try autoreleasepool {
            var turn = ReadingTurn(id: 1, prompt: "Draw", directory: image.deletingLastPathComponent().path)
            turn.publish("![Night](\(image.lastPathComponent))")
            let next = ReadingTurn(id: 2, prompt: "Next", directory: "/tmp")
            drawer.display([turn, next], codex: false, hasOlder: false)
            removed = drawer.stack.arrangedSubviews.first
            card = drawer.cards.first
            let task = try XCTUnwrap(card?.loading)
            drawer.display([next], codex: false, hasOlder: true)
            XCTAssertTrue(task.isCancelled)
            XCTAssertTrue(drawer.cards.isEmpty)
        }
        XCTAssertNil(removed)
        XCTAssertNil(card)
    }

    func testPreparedMediaFindsItsTurnEvenWithANewerPrompt() throws {
        let drawer = drawer()
        let url = try fixture(count: 6)
        let image = URL(fileURLWithPath: "/tmp").appendingPathComponent(UUID().uuidString + ".png")
        _ = try ReplyFixtures.landscape(night: true, at: image)
        defer { try? FileManager.default.removeItem(at: image) }
        let answer = "![Night](\(image.lastPathComponent))"
        let transcript = try String(contentsOf: url, encoding: .utf8)
        try transcript.replacingOccurrences(of: "Answer 5", with: answer).write(to: url, atomically: true, encoding: .utf8)
        var history = ReadingHistory(codex: false, directory: "/tmp")
        try history.read(url, working: true)
        drawer.show(ReplyPresentation(text: answer, cwd: "/tmp"))
        drawer.present(history)
        XCTAssertEqual(drawer.stack.arrangedSubviews.count, 6)
        XCTAssertEqual(drawer.cards.map { $0.file.url.lastPathComponent }, [image.lastPathComponent])
        let doc = try XCTUnwrap(drawer.scroll.documentView)
        let row = drawer.stack.arrangedSubviews[4]
        let end = row.convert(row.bounds, to: doc).maxY
        XCTAssertEqual(drawer.scroll.contentView.bounds.maxY, end + 20, accuracy: 1)
        try history.read(url, working: false)
        drawer.present(history)
        XCTAssertEqual(drawer.scroll.contentView.bounds.maxY, doc.frame.height, accuracy: 1)
    }

    func testPreparedReplyDoesNotHideOlderHistoryWhileWaitingForFlush() throws {
        let drawer = drawer()
        let url = try fixture(count: 3)
        var history = ReadingHistory(codex: false, directory: "/tmp")
        try history.read(url, working: true)
        drawer.show(ReplyPresentation(text: "Answer 3"))
        drawer.present(history)
        XCTAssertEqual(drawer.stack.arrangedSubviews.count, 3)
        XCTAssertTrue(descendants(NSTextField.self, in: drawer).contains { $0.stringValue == "Answer 3" })
        try history.read(url, working: false)
        drawer.present(history)
        XCTAssertEqual(drawer.stack.arrangedSubviews.count, 3)
        XCTAssertEqual(descendants(NSTextField.self, in: drawer).filter { $0.stringValue == "Answer 3" }.count, 1)
    }

    func testSwitchingViewsReusesThePanesLoadedPages() async throws {
        let drawer = drawer()
        let source = ReadingFeed(candidates: [try fixture(count: 15)], codex: false, directory: "/tmp")
        let loaded = expectation(description: "Initial page and older page")
        loaded.expectedFulfillmentCount = 2
        source.update(working: false, request: .latest) { _ in loaded.fulfill() }
        source.update(working: false, request: .older) { _ in loaded.fulfill() }
        await fulfillment(of: [loaded], timeout: 5)
        drawer.attach(source)
        let reader = ReadingView(frame: drawer.frame)
        reader.attach(source)
        XCTAssertTrue(reader.feed === drawer.feed)
        XCTAssertEqual(reader.stack.arrangedSubviews.count, 15)
        XCTAssertEqual(drawer.stack.arrangedSubviews.count, 15)
        drawer.attach(ReadingFeed(candidates: [], codex: true, directory: "/tmp"))
        XCTAssertTrue(drawer.stack.arrangedSubviews.isEmpty)
        XCTAssertEqual(reader.stack.arrangedSubviews.count, 15)
    }
}
