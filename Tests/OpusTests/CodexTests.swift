import XCTest
@testable import Opus
import OpusBridgeKit

final class CodexTests: XCTestCase {
    func testInteractiveAndResumeAreIndependentOfClaudeAndBridgeSettings() {
        let prefix = "cd -- '/tmp/a b' && exec codex"
        XCTAssertEqual(CodexLaunch.interactive.command(directory: "/tmp/a b"), prefix)
        XCTAssertEqual(CodexLaunch.resume(nil).command(directory: "/tmp/a b"), prefix + " resume --all")
        let id = UUID()
        XCTAssertEqual(CodexLaunch.resume(id).command(directory: "/tmp/a b", prompt: "old"),
                       prefix + " resume " + id.uuidString.lowercased())
    }

    func testBridgeQuotesOnePromptAndPreservesNotify() {
        let command = CodexLaunch.bridge(directory: "/tmp/a'b", write: false).command(directory: "/", prompt: "--help '$(echo x)'\nnext\0")
        XCTAssertEqual(command, "cd -- '/tmp/a'\\''b' && exec codex --ask-for-approval never --sandbox read-only -- '--help '\\''$(echo x)'\\''\nnext'")
        XCTAssertEqual(CodexLaunch.bridge(directory: "/", write: false).command(directory: "/", approval: .onRequest, sandbox: .workspaceWrite),
                       "cd -- '/' && exec codex --ask-for-approval on-request --sandbox workspace-write")
    }

    func testDistinctBridgeOperationRoundTrips() {
        let ask = BridgeRequest(op: .askGPT, task: "work")
        XCTAssertEqual(BridgeWire.decode(BridgeRequest.self, from: BridgeWire.line(ask)), ask)
        XCTAssertEqual(BridgeWire.decode(BridgeRequest.self, from: Data(#"{"op":"askGPT","task":"work"}"#.utf8)), ask)
    }

    private func event(_ type: String, _ id: String = "one", text: String? = nil) -> Data {
        var payload = ["type": type, "turn_id": id]
        payload["last_agent_message"] = text
        return try! JSONSerialization.data(withJSONObject: ["type": "event_msg", "payload": payload]) + Data([10])
    }

    func testCompletionMustBelongToThisTurnAndBeAWholeLine() {
        var stream = CodexRollout()
        stream.append(Data("broken\n".utf8) + event("task_started") + event("task_complete", "other", text: "wrong"))
        let complete = event("task_complete", text: "one\ntwo")
        stream.append(complete.dropLast())
        XCTAssertEqual(stream.state, .working)
        stream.append(Data([10]))
        XCTAssertEqual(stream.state, .done("one\ntwo"))
        stream.awaitNextTurn()
        stream.append(complete)
        XCTAssertEqual(stream.state, .working)
        stream.append(event("task_started", "two") + event("task_complete", "two"))
        XCTAssertEqual(stream.state, .done(""))
    }

    func testOnlyFinalAssistantTextIsAFallbackAndNeverEndsTheTurn() {
        var stream = CodexRollout()
        let final = #"{"type":"response_item","payload":{"role":"assistant","type":"message","phase":"final_answer","content":[{"type":"output_text","text":"ok"}]}}"#
        let progress = final.replacingOccurrences(of: "final_answer", with: "commentary")
        stream.append(event("task_started") + Data((progress + "\n").utf8) + event("task_complete"))
        XCTAssertEqual(stream.state, .done(""))
        stream.append(event("task_started", "two") + Data((final + "\n").utf8))
        XCTAssertEqual(stream.state, .working)
        stream.append(event("task_complete", "two"))
        XCTAssertEqual(stream.state, .done("ok"))
    }

    func testApprovalAndAbortAreNotAnswers() {
        var stream = CodexRollout()
        stream.append(event("task_started") + event("exec_approval_request"))
        XCTAssertEqual(CodexBridge.message(stream.state, session: "s")?.kind, .needsInput)
        stream.append(event("turn_aborted"))
        XCTAssertEqual(CodexBridge.message(stream.state, session: "s")?.kind, .error)
    }

    func testWriteAccessOnlyOverridesTheRequestedLaunch() {
        let launch = CodexLaunch.bridge(directory: "/tmp", write: true)
        XCTAssertEqual(launch.command(directory: "/", prompt: "work"),
                       "cd -- '/tmp' && exec codex --ask-for-approval never --sandbox workspace-write -- 'work'")
        XCTAssertEqual(launch.restarted.command(directory: "/"),
                       "cd -- '/tmp' && exec codex --ask-for-approval never --sandbox read-only")
        let request = BridgeRequest(op: .askGPT, task: "work", cwd: "/tmp", write: true)
        XCTAssertEqual(BridgeWire.decode(BridgeRequest.self, from: BridgeWire.line(request)), request)
    }

    func testCallerDirectoryAndRelativeOverrideMustBeDirectories() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let child = root.appendingPathComponent("two words")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("file")
        try Data().write(to: file)
        XCTAssertEqual(BridgeDirectory.resolve(nil), BridgeDirectory.resolve(FileManager.default.currentDirectoryPath))
        XCTAssertEqual(BridgeDirectory.resolve(nil, relativeTo: root.path), BridgeDirectory.resolve(root.path))
        XCTAssertEqual(BridgeDirectory.resolve("two words", relativeTo: root.path), BridgeDirectory.resolve(child.path))
        XCTAssertNil(BridgeDirectory.resolve("missing", relativeTo: root.path))
        XCTAssertNil(BridgeDirectory.resolve(file.path))
        XCTAssertNil(BridgeDirectory.resolve(""))
    }

    func testAskPollWaitAndFollowUpOnTheSameRollout() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try event("task_started").write(to: file)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        let bridge = CodexBridge(session: "s", record: { _, _ in }) { file }
        defer { bridge.stop() }

        let first = expectation(description: "first answer")
        var received: [BridgeMessage.Kind] = []
        bridge.start { message in
            received.append(message.kind)
            if message.isFinal {
                XCTAssertEqual(message.reply, "first")
                first.fulfill()
            }
        }
        let steering = expectation(description: "steering accepted")
        let same = expectation(description: "same turn")
        let blocked = expectation(description: "focus rechecked during work")
        bridge.request(wait: true, submit: { false }) {
            XCTAssertEqual($0.kind, .error)
            blocked.fulfill()
        }
        bridge.request(wait: true, submit: { true }) {
            if $0.kind == .accepted { steering.fulfill() }
            else {
                XCTAssertEqual($0.reply, "first")
                same.fulfill()
            }
        }
        let poll = expectation(description: "poll")
        bridge.request(wait: false) {
            XCTAssertEqual($0.kind, .working)
            poll.fulfill()
        }
        wait(for: [poll, steering, blocked], timeout: 3)
        try handle.write(contentsOf: event("task_complete", text: "first"))
        wait(for: [first, same], timeout: 3)
        XCTAssertEqual(received, [.accepted, .done])

        let follow = expectation(description: "follow-up")
        let read = expectation(description: "waiting reader")
        bridge.request(wait: true, submit: { true }) { message in
            if message.kind == .accepted {
                self.expectSecondTurn(handle)
            } else {
                XCTAssertEqual(message.reply, "second")
                follow.fulfill()
            }
        }
        bridge.request(wait: true) { message in
            if message.isFinal {
                XCTAssertEqual(message.reply, "second")
                read.fulfill()
            }
        }
        wait(for: [follow, read], timeout: 3)
    }

    private func expectSecondTurn(_ handle: FileHandle) {
        do {
            try handle.write(contentsOf: event("task_started", "two") + event("task_complete", "two", text: "second"))
        } catch { XCTFail("cannot append test turn") }
    }

    func testFollowUpRefusesAReplacedRolloutOrFocusedPane() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try (event("task_started") + event("task_complete", text: "ready")).write(to: file)
        let bridge = CodexBridge(session: "s", record: { _, _ in }) { file }
        defer { bridge.stop() }

        let ready = expectation(description: "ready")
        bridge.start { if $0.kind == .done { ready.fulfill() } }
        wait(for: [ready], timeout: 3)
        let focused = expectation(description: "focused")
        bridge.request(wait: true, submit: { false }) {
            XCTAssertEqual($0.kind, .error)
            focused.fulfill()
        }
        wait(for: [focused], timeout: 3)

        try Data().write(to: file, options: .atomic)
        let changed = expectation(description: "file replaced")
        bridge.request(wait: true, submit: { XCTFail("stale paste"); return true }) {
            XCTAssertEqual($0.kind, .error)
            changed.fulfill()
        }
        wait(for: [changed], timeout: 3)
    }

    func testCloseFailsEveryPendingRequest() {
        let bridge = CodexBridge(session: "s") { nil }
        var messages: [BridgeMessage.Kind] = []
        bridge.start { messages.append($0.kind) }
        bridge.request(wait: true) { messages.append($0.kind) }
        bridge.stop()
        XCTAssertEqual(messages, [.accepted, .error, .error])
    }
}

extension CodexTests {
    func testRecordedActivityTracksApprovalQuestionAbortAndCompletion() {
        var cursor = CodexRollout()
        XCTAssertEqual(cursor.activity, .idle)
        cursor.append(event("task_started"))
        XCTAssertEqual(cursor.activity, .working)
        cursor.append(event("exec_approval_request"))
        XCTAssertEqual(cursor.activity, .needsInput)
        cursor.append(event("exec_command_begin", "other"))
        XCTAssertEqual(cursor.activity, .needsInput)
        cursor.append(event("exec_command_begin"))
        XCTAssertEqual(cursor.activity, .working)
        cursor.append(event("request_user_input"))
        XCTAssertEqual(cursor.activity, .needsInput)
        cursor.append(event("turn_aborted"))
        XCTAssertEqual(cursor.activity, .idle)
        cursor.append(event("task_started", "two") + event("task_complete", "two", text: "ok"))
        XCTAssertEqual(cursor.activity, .done)
    }

    func testNeverSteerStartupOrAPermissionDialog() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        for bytes in [Data(), event("task_started") + event("apply_patch_approval_request")] {
            try bytes.write(to: file)
            let bridge = CodexBridge(session: "s", record: { _, _ in }) { file }
            let refused = expectation(description: "refused")
            bridge.request(wait: true, submit: { XCTFail("unsafe paste"); return true }) {
                XCTAssertEqual($0.kind, .error)
                refused.fulfill()
            }
            wait(for: [refused], timeout: 3)
            bridge.stop()
        }
    }

    func testSteeringKeepsTheFinalAnswerEvenIfAnotherTurnStartsDuringThePoll() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try event("task_started").write(to: file)
        let bridge = CodexBridge(session: "s", record: { _, _ in }) { file }
        defer { bridge.stop() }
        let done = expectation(description: "same completion")
        done.expectedFulfillmentCount = 2
        let accepted = expectation(description: "submitted")
        bridge.start { message in
            if message.isFinal {
                XCTAssertEqual(message.reply, "BLUE")
                done.fulfill()
            }
        }
        bridge.request(wait: true, submit: { true }) { message in
            if message.kind == .accepted { accepted.fulfill() }
            else {
                XCTAssertEqual(message.reply, "BLUE")
                done.fulfill()
            }
        }
        wait(for: [accepted], timeout: 3)
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: event("task_complete", text: "BLUE") + event("task_started", "two")
                         + event("task_complete", "two", text: "later"))
        try handle.close()
        wait(for: [done], timeout: 3)
        XCTAssertEqual(bridge.activity, .done)
        bridge.markSeen()
        XCTAssertEqual(bridge.activity, .idle)
        let latest = expectation(description: "latest answer")
        bridge.request(wait: false) {
            XCTAssertEqual($0.reply, "later")
            latest.fulfill()
        }
        wait(for: [latest], timeout: 3)
        XCTAssertEqual(bridge.activity, .idle)
    }
}

extension CodexTests {
    func testOnlyTheMatchingToolResponseReleasesAQuestion() {
        var stream = CodexRollout()
        stream.append(event("task_started"))
        func tool(_ type: String, _ id: String) -> Data {
            let item = ["type": type, "name": "request_user_input", "call_id": id]
            return try! JSONSerialization.data(withJSONObject: ["type": "response_item", "payload": item]) + Data([10])
        }
        stream.append(tool("function_call", "question"))
        XCTAssertEqual(stream.activity, .needsInput)
        stream.append(tool("function_call_output", "unrelated"))
        XCTAssertEqual(stream.activity, .needsInput)
        stream.append(tool("function_call_output", "question"))
        XCTAssertEqual(stream.activity, .working)
    }
}

extension CodexTests {
    func testManualTurnsRefreshWithoutBridgeWaitersAndStopOnClose() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try event("task_started").write(to: file)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        let monitor = CodexBridge(session: "manual", record: { _, _ in XCTFail("No delegated handle") }) { file }
        let working = expectation(description: "manual turn")
        let done = expectation(description: "completion")
        let waiting = expectation(description: "next question")
        monitor.onActivity = { [weak monitor] in
            switch monitor?.activity {
            case .working: working.fulfill()
            case .done: done.fulfill()
            case .needsInput: waiting.fulfill()
            default: break
            }
        }
        monitor.monitor()
        wait(for: [working], timeout: 4)
        try handle.write(contentsOf: event("task_complete", text: "done"))
        wait(for: [done], timeout: 4)
        monitor.markSeen()
        XCTAssertEqual(monitor.activity, .idle)
        try handle.write(contentsOf: event("task_started", "two") + event("request_user_input", "two"))
        wait(for: [waiting], timeout: 4)
        monitor.markSeen()
        XCTAssertEqual(monitor.activity, .needsInput)
        monitor.stop()
        XCTAssertEqual(monitor.activity, .idle)
    }
}
