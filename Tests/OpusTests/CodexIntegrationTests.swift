import XCTest
import SwiftTerm
import OpusBridgeKit
@testable import Opus

/// The TUI probes its terminal before submitting the first prompt. Reply
/// even when a query straddles two PTY reads. Never save the screen output.
private struct TerminalQueries {
    private static let esc = "\u{1B}"
    private static let replies: [(query: [UInt8], answer: [UInt8])] = {
        var pairs = [("[6n", "[1;1R"), ("[c", "[?1;2c"), ("[0c", "[?1;2c"), ("[?u", "[?0u")]
        for end in ["\u{07}", esc + "\\"] {
            pairs.append(("]10;?" + end, "]10;rgb:ffff/ffff/ffff" + end))
            pairs.append(("]11;?" + end, "]11;rgb:0000/0000/0000" + end))
        }
        return pairs.map { (Array((esc + $0.0).utf8), Array((esc + $0.1).utf8)) }
    }()

    private var pending: [UInt8] = []

    mutating func receive(_ bytes: ArraySlice<UInt8>) -> [UInt8] {
        var response: [UInt8] = []
        for byte in bytes {
            if pending.isEmpty && byte != 0x1B { continue }
            pending.append(byte)
            if let match = Self.replies.first(where: { $0.query == pending }) {
                response += match.answer
                pending.removeAll(keepingCapacity: true)
            } else if !Self.replies.contains(where: { $0.query.starts(with: pending) }) {
                pending = byte == 0x1B ? [byte] : []
            }
        }
        return response
    }
}

private final class CodexTestTerminal: LocalProcessDelegate {
    private var queries = TerminalQueries()
    lazy var process = LocalProcess(delegate: self, dispatchQueue: .main)
    var onExit: (() -> Void)?

    func getWindowSize() -> winsize {
        winsize(ws_row: 40, ws_col: 120, ws_xpixel: 0, ws_ypixel: 0)
    }

    func dataReceived(slice: ArraySlice<UInt8>) {
        let response = queries.receive(slice)
        if !response.isEmpty { process.send(data: response[...]) }
    }

    func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
        onExit?()
    }
}

final class CodexIntegrationTests: XCTestCase {
    func testStartupQueriesAcrossReads() {
        var parser = TerminalQueries()
        let input = "text\u{1B}[6n\u{1B}[c\u{1B}]10;?\u{07}\u{1B}]11;?\u{1B}\\"
        let bytes = input.utf8.flatMap { parser.receive([$0][...]) }
        XCTAssertEqual(String(decoding: bytes, as: UTF8.self),
                       "\u{1B}[1;1R\u{1B}[?1;2c\u{1B}]10;rgb:ffff/ffff/ffff\u{07}\u{1B}]11;rgb:0000/0000/0000\u{1B}\\")
    }

    func testLiveCodexBridge() throws {
        guard ProcessInfo.processInfo.environment["OPUS_CODEX_E2E"] == "1" else {
            throw XCTSkip("Set OPUS_CODEX_E2E=1 to run three live Codex turns in a trusted working directory.")
        }
        // swift test runs from the package root, which Codex may not trust yet:
        // an untrusted folder stops the TUI on its trust prompt before any turn.
        let cwd = try XCTUnwrap(BridgeDirectory.resolve(ProcessInfo.processInfo.environment["OPUS_CODEX_E2E_DIR"]))
        let prompt = "Reply with exactly: READY"
        let launch = CodexLaunch.bridge(directory: cwd, write: false)
        let command = launch.command(directory: cwd, prompt: prompt)
        let terminal = CodexTestTerminal()
        let locator = CodexRolloutLocator(directory: cwd, task: prompt)
        let bridge = CodexBridge(session: "codex-" + UUID().uuidString, record: { _, _ in }) { locator.find() }
        terminal.onExit = { bridge.stop() }
        try terminal.process.startProcessChecked(executable: "/bin/zsh", args: ["-l", "-i", "-c", command],
                                                 environment: SpawnEnvironment.make()).get()
        defer {
            terminal.onExit = nil
            bridge.stop()
            terminal.process.terminate()
        }

        let first = expectation(description: "Codex completed the initial task")
        var ready = false
        bridge.start { message in
            guard message.isFinal else { return }
            XCTAssertEqual(message.kind, .done, message.message ?? "No answer")
            ready = message.reply?.trimmingCharacters(in: .whitespacesAndNewlines) == "READY"
            XCTAssertTrue(ready, "Expected READY")
            first.fulfill()
        }
        wait(for: [first], timeout: 120)
        guard ready else { return }
        guard terminal.process.running else { return XCTFail("The Codex tab exited before the follow-up.") }

        let follow = expectation(description: "Codex completed the follow-up in the same PTY")
        bridge.request(wait: true, submit: {
            TerminalContainerView.submitPrompt("Reply with exactly: SECOND", bracketed: true) {
                terminal.process.send(data: $0)
            }
            return true
        }) { message in
            guard message.isFinal else { return }
            XCTAssertEqual(message.kind, .done, message.message ?? "No follow-up")
            XCTAssertTrue(message.reply?.trimmingCharacters(in: .whitespacesAndNewlines) == "SECOND", "Expected SECOND")
            follow.fulfill()
        }
        wait(for: [follow], timeout: 120)

        let started = expectation(description: "The long turn started")
        let original = expectation(description: "Original caller received BLUE")
        let steering = expectation(description: "Steering caller received BLUE")
        bridge.onActivity = {
            if bridge.activity == .working {
                bridge.onActivity = nil
                started.fulfill()
            }
        }
        defer { bridge.onActivity = nil }
        func submit(_ text: String) -> Bool {
            guard terminal.process.running else { return false }
            TerminalContainerView.submitPrompt(text, bracketed: true) { terminal.process.send(data: $0) }
            return true
        }
        func checkBlue(_ message: BridgeMessage, _ done: XCTestExpectation) {
            guard message.isFinal else { return }
            XCTAssertEqual(message.kind, .done, message.message ?? "No steered answer")
            XCTAssertEqual(message.reply?.trimmingCharacters(in: .whitespacesAndNewlines), "BLUE")
            done.fulfill()
        }
        bridge.request(wait: true, submit: {
            submit("Run the shell command sleep 12, wait for it to finish, then reply with exactly DONE.")
        }) { checkBlue($0, original) }
        wait(for: [started], timeout: 30)
        let turn = try XCTUnwrap(bridge.rollout.turn)
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
            bridge.request(wait: true, submit: {
                guard bridge.rollout.turn == turn else { return false }
                return submit("Reply with exactly BLUE instead.")
            }) { checkBlue($0, steering) }
        }
        wait(for: [original, steering], timeout: 120)
        XCTAssertEqual(bridge.rollout.starts, 3)
    }
}
