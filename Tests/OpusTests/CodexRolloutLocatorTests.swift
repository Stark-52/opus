import XCTest
@testable import Opus

final class CodexRolloutLocatorTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let calendar = Calendar(identifier: .gregorian)
    private var start: Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 23, minute: 59, second: 58))!
    }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func locator(_ task: String) -> CodexRolloutLocator {
        CodexRolloutLocator(directory: root.path, task: task, start: start, root: root)
    }

    private func row(_ type: String, _ payload: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["type": type, "payload": payload]) + Data([10])
    }

    private func user(_ text: String) throws -> Data {
        try row("response_item", ["type": "message", "role": "user",
                                  "content": [["type": "input_text", "text": text]]])
    }

    private func fixture(_ task: String?, cwd: String? = nil, originator: String = "codex-tui",
                         delay: TimeInterval = 0.8, answer: String? = nil) throws -> URL {
        let id = UUID().uuidString.lowercased()
        let date = start.addingTimeInterval(delay)
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.timeZone = calendar.timeZone
        stamp.dateFormat = "yyyy/MM/dd"
        let day = root.appendingPathComponent(stamp.string(from: date))
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        stamp.dateFormat = "yyyy-MM-dd'T'HH-mm-ss"
        let file = day.appendingPathComponent("rollout-\(stamp.string(from: date))-\(id).jsonl")
        let timestamp = ISO8601DateFormatter()
        timestamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var data = try row("session_meta", ["timestamp": timestamp.string(from: date), "id": id, "source": "vscode",
                                           "originator": originator, "cli_version": "0.178.0", "cwd": cwd ?? root.path])
        data += try row("event_msg", ["type": "task_started", "turn_id": "first"])
        data += try row("response_item", ["type": "message", "role": "user",
                                          "content": [["type": "input_text", "text": "# AGENTS.md instructions"],
                                                      ["type": "input_text", "text": "environment context"]]])
        if let task { data += try user(task) }
        if let answer {
            data += try row("response_item", ["type": "message", "role": "assistant", "phase": "final_answer",
                                              "content": [["type": "output_text", "text": answer]]])
            data += try row("event_msg", ["type": "task_complete", "turn_id": "first", "last_agent_message": answer])
        }
        try data.write(to: file)
        return file
    }

    func testTwoSimultaneousAsksInOneWorkspaceReturnTheirOwnAnswers() throws {
        let a = locator("first")
        let b = locator("second")
        let second = try fixture("second", answer: "B")
        let first = try fixture("first", answer: "A")
        let ready = expectation(description: "two distinct replies")
        ready.expectedFulfillmentCount = 2
        let bridges = [("a", a, first, "A"), ("b", b, second, "B")].map { id, locator, file, answer in
            let bridge = CodexBridge(session: id, record: { url, _ in XCTAssertEqual(url, file) }) {
                locator.find(now: self.start.addingTimeInterval(1))
            }
            bridge.start { message in
                if message.isFinal {
                    XCTAssertEqual(message.reply, answer)
                    ready.fulfill()
                }
            }
            return bridge
        }
        defer { bridges.forEach { $0.stop() } }
        wait(for: [ready], timeout: 4)
    }

    func testRejectsOldFilesOtherDirectoriesOtherClientsAndPartialMatches() throws {
        let search = locator("READY")
        _ = try fixture("READY", delay: -1)
        _ = try fixture("READY", cwd: root.deletingLastPathComponent().path)
        _ = try fixture("READY", originator: "other")
        let other = try fixture("say READY", answer: "READY")
        let handle = try FileHandle(forWritingTo: other)
        try handle.seekToEnd()
        try handle.write(contentsOf: row("event_msg", ["type": "task_started", "turn_id": "later"]) + user("READY"))
        try handle.close()
        XCTAssertNil(search.find(now: start.addingTimeInterval(1)))
    }

    func testWaitsForCompleteTaskAfterInstructionsAcrossMidnight() throws {
        let task = "two lines\nwith quotes ' and é"
        let search = locator(task)
        let file = try fixture(nil, delay: 3)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: user(task).dropLast())
        let now = start.addingTimeInterval(4)
        XCTAssertNil(search.find(now: now))
        try handle.write(contentsOf: Data([10]))
        XCTAssertEqual(search.find(now: now), file)
    }

    func testMetadataSeparatesLaunchesWithinOneSecondAndResolvesSymlinks() throws {
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
        let search = CodexRolloutLocator(directory: alias.path, task: "same",
                                         start: start.addingTimeInterval(0.5), root: root)
        _ = try fixture("same", delay: 0.25)
        XCTAssertNil(search.find(now: start.addingTimeInterval(0.6)))
        let expected = try fixture("same", delay: 0.75)
        XCTAssertEqual(search.find(now: start.addingTimeInterval(1)), expected)
    }

    func testOneRolloutCannotBeClaimedByTwoLiveTabs() throws {
        let a = locator("same")
        let b = locator("same")
        let first = try fixture("same")
        XCTAssertEqual(a.find(now: start), first)
        XCTAssertNil(b.find(now: start))
        let second = try fixture("same")
        XCTAssertEqual(b.find(now: start), second)
        XCTAssertEqual(a.find(now: start), first)
    }
}
