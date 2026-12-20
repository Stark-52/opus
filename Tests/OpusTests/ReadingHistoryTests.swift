import AppKit
import XCTest
@testable import Opus

final class ReadingHistoryTests: XCTestCase {
    private var file: URL!
    private var directory: String { file.deletingLastPathComponent().path }

    override func setUpWithError() throws {
        file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: file)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: file)
    }

    private func append(_ text: String, newline: Bool = true) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((text + (newline ? "\n" : "")).utf8))
    }

    private func ask(_ n: Int) -> String {
        #"{"type":"user","message":{"content":"Question \#(n)"}}"#
    }

    private func say(_ text: String) -> String {
        #"{"type":"assistant","message":{"content":[{"type":"text","text":"\#(text)"}]}}"#
    }

    func testClaudeCommentaryIsHiddenWhileWorkingAndToolsAreCounted() throws {
        var feed = ReadingHistory(codex: false, directory: directory)
        try append(ask(1))
        try append(say("Looking"))
        try feed.read(file, working: true)
        XCTAssertNil(feed.turns.first?.answer)
        try append(#"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Read"}]}}"#)
        try append(#"{"type":"user","message":{"content":[{"type":"tool_result","content":"hidden"}]}}"#)
        try append(#"{"type":"user","isMeta":true,"message":{"content":"hidden"}}"#)
        try append(#"{"type":"assistant","isSidechain":true,"message":{"content":[{"type":"text","text":"hidden"}]}}"#)
        try append(say("Answer"))
        try feed.read(file, working: true)
        XCTAssertEqual(feed.activity, "Read")
        XCTAssertNil(feed.turns.first?.answer)
        try feed.read(file, working: false)
        XCTAssertEqual(feed.turns.count, 1)
        XCTAssertEqual(feed.turns[0].actions, 1)
        XCTAssertEqual(feed.turns[0].answer?.text, "Answer")
    }

    func testOlderPagesAndNewAnswersMeetAtWholeTurns() throws {
        var feed = ReadingHistory(codex: false, directory: directory)
        for n in 1...8 {
            try append(ask(n))
            if n == 7 { try append(#"{"type":"progress","payload":"\#(String(repeating: "x", count: 300000))"}"#) }
            try append(say("Answer \(n)"))
        }
        try feed.read(file, working: false, pageSize: 3)
        XCTAssertEqual(feed.turns.map(\.prompt), ["Question 6", "Question 7", "Question 8"])
        XCTAssertTrue(feed.hasOlder)
        let bottom = feed.turns.last?.id
        try append(ask(9))
        try append(say("Answer 9"))
        try feed.read(file, request: .older, working: false, pageSize: 3)
        XCTAssertEqual(feed.turns.count, 7)
        XCTAssertEqual(feed.turns[5].id, bottom)
        try feed.read(file, request: .older, working: false, pageSize: 3)
        XCTAssertFalse(feed.hasOlder)
        XCTAssertEqual(feed.turns.compactMap { $0.answer?.text }, (1...9).map { "Answer \($0)" })
        let offset = feed.offset
        try feed.read(file, request: .stay, working: false, pageSize: 3)
        XCTAssertEqual(feed.offset, offset)
        XCTAssertEqual(Set(feed.turns.map(\.id)).count, 9)
    }

    func testSlidingWindowInBothDirectionsWithLiveAppends() throws {
        for codex in [false, true] {
            try Data().write(to: file)
            var history = ReadingHistory(codex: codex, directory: directory)
            func add(_ n: Int) throws {
                if codex {
                    try append("""
                    {"type":"event_msg","payload":{"type":"task_started","turn_id":"\(n)"}}
                    {"type":"event_msg","payload":{"type":"user_message","message":"Question \(n)"}}
                    {"type":"event_msg","payload":{"type":"task_complete","turn_id":"\(n)","last_agent_message":"Answer \(n)"}}
                    """)
                } else {
                    try append(ask(n))
                    try append(say("Answer \(n)"))
                }
            }
            func check(_ request: ReadingHistory.Request, _ range: ClosedRange<Int>, line: UInt = #line) throws {
                try history.read(file, request: request, working: false, pageSize: 3)
                XCTAssertEqual(history.turns.map(\.prompt), range.map { "Question \($0)" }, line: line)
                XCTAssertEqual(history.turns.compactMap { $0.answer?.text }, range.map { "Answer \($0)" }, line: line)
                XCTAssertEqual(history.hasOlder, range.lowerBound > 1, line: line)
            }
            for n in 1...15 { try add(n) }
            try check(.latest, 13...15)
            let id = history.turns[1].id
            try add(16)
            try check(.latest, 14...16)
            XCTAssertEqual(history.turns.first?.id, id)
            try check(.older, 11...16)
            try check(.older, 8...16)
            try add(17)
            try check(.stay, 8...16)
            XCTAssertTrue(history.hasNewer)
            try check(.older, 5...13)
            try check(.older, 2...10)
            try check(.older, 1...9)
            try add(18)
            try check(.stay, 1...9)
            try check(.newer, 4...12)
            try check(.newer, 7...15)
            try check(.newer, 10...18)
            XCTAssertFalse(history.hasNewer)
            try check(.latest, 16...18)
            try check(.older, 13...18)
            try check(.older, 10...18)
            try check(.older, 7...15)
            try check(.latest, 16...18)
            for n in 19...50 { try add(n) }
            try check(.latest, 48...50)
            try check(.older, 45...50)
        }
    }

    func testForwardPageKeepsUnfinishedClaudeAnswerPending() throws {
        var history = ReadingHistory(codex: false, directory: directory)
        for n in 1...9 {
            try append(ask(n))
            try append(say("Answer \(n)"))
        }
        for request in [ReadingHistory.Request.latest, .older, .older, .older] {
            try history.read(file, request: request, working: true, pageSize: 2)
        }
        XCTAssertTrue(history.hasNewer)
        try history.read(file, request: .newer, working: true, pageSize: 2)
        XCTAssertFalse(history.hasNewer)
        XCTAssertNil(history.turns.last?.answer)
        try history.read(file, working: false, pageSize: 2)
        XCTAssertEqual(history.turns.compactMap { $0.answer?.text }, ["Answer 8", "Answer 9"])
    }

    func testIncompleteTailAndReplacedSession() throws {
        var feed = ReadingHistory(codex: false, directory: directory)
        try append(ask(1))
        try append(say("First"), newline: false)
        try feed.read(file, working: false)
        XCTAssertNil(feed.turns.first?.answer)
        try append("")
        try feed.read(file, working: false)
        XCTAssertEqual(feed.turns.first?.answer?.text, "First")
        try Data((ask(2) + "\n").utf8).write(to: file, options: .atomic)
        try feed.read(file, working: false)
        XCTAssertEqual(feed.turns.map(\.prompt), ["Question 2"])
    }

    func testCodexUsesUserEventsAndOnlyMatchedCompletion() throws {
        var feed = ReadingHistory(codex: true, directory: directory)
        try append("""
        {"type":"event_msg","payload":{"type":"task_started","turn_id":"a"}}
        {"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"# AGENTS.md rules"}]}}
        {"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Task"}]}}
        {"type":"event_msg","payload":{"type":"user_message","message":"Task"}}
        {"type":"event_msg","payload":{"type":"agent_message","phase":"commentary","message":"Inspecting"}}
        {"type":"response_item","payload":{"type":"custom_tool_call","name":"apply_patch"}}
        {"type":"event_msg","payload":{"type":"user_message","message":"Steer"}}
        {"type":"event_msg","payload":{"type":"task_complete","turn_id":"different","last_agent_message":"No"}}
        """)
        try feed.read(file, working: true)
        XCTAssertEqual(feed.turns.first?.prompt, "Task\nSteer")
        XCTAssertNil(feed.turns.first?.answer)
        XCTAssertEqual(feed.activity, "apply_patch")
        try append("""
        {"type":"event_msg","payload":{"type":"task_complete","turn_id":"a","last_agent_message":"Done"}}
        {"type":"event_msg","payload":{"type":"task_started","turn_id":"b"}}
        {"type":"event_msg","payload":{"type":"user_message","message":"Again"}}
        {"type":"event_msg","payload":{"type":"task_complete","turn_id":"a","last_agent_message":"Stale"}}
        """)
        try feed.read(file, working: true)
        XCTAssertEqual(feed.turns.count, 2)
        XCTAssertEqual(feed.turns.first?.answer?.text, "Done")
        XCTAssertNil(feed.turns.last?.answer)
    }

    func testCodexPagingAndFinalMessageFallback() throws {
        var feed = ReadingHistory(codex: true, directory: directory)
        for n in 1...4 {
            try append("""
            {"type":"event_msg","payload":{"type":"task_started","turn_id":"\(n)"}}
            {"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Question \(n)"}]}}
            {"type":"event_msg","payload":{"type":"agent_message","phase":"final_answer","message":"Answer \(n)"}}
            {"type":"event_msg","payload":{"type":"task_complete","turn_id":"\(n)"}}
            """)
        }
        try feed.read(file, working: false, pageSize: 2)
        XCTAssertEqual(feed.turns.map(\.prompt), ["Question 3", "Question 4"])
        try feed.read(file, request: .older, working: false, pageSize: 2)
        XCTAssertEqual(feed.turns.compactMap { $0.answer?.text }, (1...4).map { "Answer \($0)" })
    }

    func testCodexResumedPageUsesSessionDirectoryUntilContextChanges() throws {
        var feed = ReadingHistory(codex: true, directory: directory)
        try append("""
        {"type":"session_meta","payload":{"cwd":"/tmp/original"}}
        {"type":"event_msg","payload":{"type":"task_started","turn_id":"a"}}
        {"type":"event_msg","payload":{"type":"task_complete","turn_id":"a","last_agent_message":"Previous"}}
        {"type":"event_msg","payload":{"type":"task_started","turn_id":"b"}}
        {"type":"event_msg","payload":{"type":"task_complete","turn_id":"b","last_agent_message":"Second"}}
        {"type":"event_msg","payload":{"type":"task_started","turn_id":"c"}}
        {"type":"turn_context","payload":{"cwd":"/tmp/later"}}
        {"type":"event_msg","payload":{"type":"task_complete","turn_id":"c","last_agent_message":"Third"}}
        """)
        try feed.read(file, working: false, pageSize: 2)
        XCTAssertEqual(feed.turns.compactMap { $0.answer?.cwd }, ["/tmp/original", "/tmp/later"])
    }

    func testAnInterruptedCodexTurnDoesNotPublishCommentary() throws {
        var feed = ReadingHistory(codex: true, directory: directory)
        try append("""
        {"type":"event_msg","payload":{"type":"task_started","turn_id":"a"}}
        {"type":"event_msg","payload":{"type":"user_message","message":"First"}}
        {"type":"event_msg","payload":{"type":"agent_message","phase":"commentary","message":"Checking"}}
        {"type":"event_msg","payload":{"type":"turn_aborted","turn_id":"a"}}
        {"type":"event_msg","payload":{"type":"task_complete","turn_id":"a","last_agent_message":"Late"}}
        """)
        try feed.read(file, working: false)
        XCTAssertNil(feed.turns.first?.answer)
        XCTAssertEqual(feed.turns.first?.prompt, "First")
    }

    func testMenuAndApprovalRequireTerminal() {
        XCTAssertTrue(ReadingMode.needsTerminal(["↑↓ navigate", "Enter to select   Esc to cancel"]))
        XCTAssertFalse(ReadingMode.needsTerminal(["Loading", "Esc to interrupt"]))
        XCTAssertFalse(ReadingMode.shouldRead(preferred: true, supported: true, activity: .needsInput, picker: false))
        XCTAssertFalse(ReadingMode.shouldRead(preferred: true, supported: true, activity: .idle, picker: true))
        XCTAssertTrue(ReadingMode.shouldRead(preferred: true, supported: true, activity: .working, picker: false))
        XCTAssertFalse(ReadingMode.shouldRead(preferred: false, supported: true, activity: .done, picker: false))
    }
}

final class ReadingViewTests: XCTestCase {
    @MainActor
    func testPromptReturnAndShiftReturn() throws {
        _ = NSApplication.shared
        let reader = ReadingView(frame: NSRect(x: 0, y: 0, width: 480, height: 320))
        let prompt = reader.prompt
        var sent: [String] = []
        reader.onSubmit = { sent.append(prompt.string) }
        func enter(_ flags: NSEvent.ModifierFlags = [], repeated: Bool = false) throws {
            let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: 0, windowNumber: 0, context: nil, characters: "\r",
                charactersIgnoringModifiers: "\r", isARepeat: repeated, keyCode: 36))
            prompt.keyDown(with: key)
        }
        prompt.string = "One"
        prompt.setSelectedRange(NSRange(location: 3, length: 0))
        try enter(.shift)
        XCTAssertTrue(sent.isEmpty)
        try enter()
        try enter(repeated: true)
        XCTAssertEqual(sent, ["One\n"])
    }

    @MainActor
    func testAppendFollowsBottomUnlessReadingOlderTurns() throws {
        _ = NSApplication.shared
        let reader = ReadingView(frame: NSRect(x: 0, y: 0, width: 520, height: 400))
        let scroll = try XCTUnwrap(reader.subviews.compactMap { $0 as? NSScrollView }.first)
        let document = try XCTUnwrap(scroll.documentView)
        var turns = (2...8).map { ReadingTurn(id: UInt64($0), prompt: "Test", directory: "/tmp") }
        reader.display(turns, codex: true, hasOlder: true)
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, 20)
        turns.append(ReadingTurn(id: 9, prompt: "Test", directory: "/tmp"))
        reader.display(turns, codex: true, hasOlder: true)
        XCTAssertEqual(scroll.contentView.bounds.maxY, document.frame.height, accuracy: 1)
        var older = 0
        reader.onPage = { _ in older += 1 }
        document.scroll(NSPoint(x: 0, y: 10))
        NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
        XCTAssertEqual(older, 1)
        let height = document.frame.height
        turns.insert(ReadingTurn(id: 1, prompt: "Prior", directory: "/tmp"), at: 0)
        reader.display(turns, codex: true, hasOlder: false)
        XCTAssertEqual(scroll.contentView.bounds.minY, 10 + document.frame.height - height, accuracy: 1)
        let y = scroll.contentView.bounds.minY
        turns[turns.count - 1].publish("New answer")
        reader.display(turns, codex: true, hasOlder: false)
        XCTAssertEqual(scroll.contentView.bounds.minY, y, accuracy: 1)
    }

    func testCommandsLeaveReadingButPathsDoNot() {
        XCTAssertTrue(ReadingMode.isCommand("/model"))
        XCTAssertTrue(ReadingMode.isCommand("/config options"))
        XCTAssertFalse(ReadingMode.isCommand("/tmp/document.pdf"))
    }
}

final class ReadingPromptTests: XCTestCase {
    func testWhatAPersonTypedIsShownAsIs() {
        XCTAssertEqual(ReadingHistory.shownPrompt("Vérifie le fondu", compacted: false)?.text, "Vérifie le fondu")
        XCTAssertEqual(ReadingHistory.shownPrompt("Vérifie le fondu", compacted: false)?.notice, false)
    }

    func testBackgroundReportsAndSummariesAreNotices() {
        let report = ReadingHistory.shownPrompt("<task-notification>\n<task-id>x</task-id>\n</task-notification>", compacted: false)
        XCTAssertEqual(report?.notice, true)
        XCTAssertEqual(report?.text, "Tâche de fond terminée")
        XCTAssertEqual(ReadingHistory.shownPrompt("This session is being continued…", compacted: true)?.notice, true)
    }

    func testCommandsShowWhatWasTyped() {
        let slash = "<command-name>/resume</command-name>\n<command-message>resume</command-message>\n<command-args>abc</command-args>"
        XCTAssertEqual(ReadingHistory.shownPrompt(slash, compacted: false)?.text, "/resume abc")
        XCTAssertEqual(ReadingHistory.shownPrompt("<bash-input>ls</bash-input>", compacted: false)?.text, "! ls")
    }

    func testCommandOutputOpensNoTurn() {
        XCTAssertNil(ReadingHistory.shownPrompt("<bash-stdout>ok</bash-stdout><bash-stderr></bash-stderr>", compacted: false))
        XCTAssertNil(ReadingHistory.shownPrompt("<local-command-stdout>done</local-command-stdout>", compacted: false))
    }
}
