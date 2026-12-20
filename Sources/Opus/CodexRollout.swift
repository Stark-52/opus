// Follow a single append-only conversation, including a partial last line.

import Darwin
import Foundation

struct CodexRollout {
    enum State: Equatable {
        case working
        case done(String)
        case needsInput
        case aborted
    }

    private(set) var state: State = .working
    var awaitingStart: Bool { state == .working && turn == nil }
    private(set) var turn: String?
    private(set) var firstEnd: State?
    // The bridge needs the first ending in a poll, the drawer needs the last
    // completion even when the next prompt has already started.
    private(set) var completion: (turn: String, text: String)?
    private(set) var starts = 0
    private var resumedAt: Date?

    init(resumedAt: Date? = nil, cwd: String? = nil) {
        self.resumedAt = resumedAt
        self.cwd = cwd
    }

    var activity: PaneActivity {
        switch state {
        case .working: return awaitingStart ? .idle : .working
        case .done: return .done
        case .needsInput: return .needsInput
        case .aborted: return .idle
        }
    }

    private var answer: String?
    private var waitingCall: String?
    private var partial = Data()
    private(set) var latestReply: String?
    private(set) var replyDirectory: String?
    private(set) var cwd: String?
    private(set) var offset: UInt64 = 0
    private var inode: ino_t?

    /// A follow-up reserves the pane before its Return reaches the PTY.
    /// No earlier completion can satisfy it, even if a line was split.
    mutating func awaitNextTurn() {
        turn = nil
        answer = nil
        waitingCall = nil
        state = .working
    }

    mutating func read(_ file: URL) throws {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        // A replaced or truncated file cannot safely receive a follow-up
        // using the previous conversation's idle state and byte offset.
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0, info.st_size >= offset,
              inode == nil || inode == info.st_ino else { throw CocoaError(.fileReadCorruptFile) }
        firstEnd = nil
        completion = nil
        // Resume can reopen a transcript hundreds of megabytes long.
        if inode == nil, resumedAt != nil, info.st_size > 1024 * 1024 {
            offset = UInt64(info.st_size) - 1024 * 1024
        }
        inode = info.st_ino
        try handle.seek(toOffset: offset)
        while let chunk = try handle.read(upToCount: 256 * 1024), !chunk.isEmpty {
            append(chunk)
            offset += UInt64(chunk.count)
        }
    }

    mutating func append(_ bytes: Data) {
        var start = bytes.startIndex
        while let end = bytes[start...].firstIndex(of: 10) {
            partial.append(bytes[start..<end])
            consume(partial)
            partial.removeAll(keepingCapacity: false)
            start = end + 1
        }
        partial.append(bytes[start...])
    }

    private mutating func consume(_ line: Data) {
        guard let row = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
        consume(row)
    }

    mutating func consume(_ row: [String: Any]) {
        guard let payload = row["payload"] as? [String: Any] else { return }
        if let kind = row["type"] as? String, ["session_meta", "turn_context"].contains(kind),
           let directory = payload["cwd"] as? String, directory.hasPrefix("/") {
            cwd = directory
            return
        }
        guard let type = payload["type"] as? String else { return }
        if row["type"] as? String == "response_item" {
            guard turn != nil else { return }
            if type == "function_call" || type == "custom_tool_call" { answer = nil }
            if type == "function_call", let name = payload["name"] as? String,
               ["request_user_input", "request_permissions"].contains(name) {
                waitingCall = payload["call_id"] as? String
                state = .needsInput
            } else if state == .needsInput, ["function_call_output", "custom_tool_call_output"].contains(type),
                      waitingCall == nil || payload["call_id"] as? String == waitingCall {
                waitingCall = nil
                state = .working
            }
            if type == "message", payload["role"] as? String == "assistant",
               payload["phase"] as? String == "final_answer",
               let content = payload["content"] as? [[String: Any]] {
                answer = content.filter { $0["type"] as? String == "output_text" }
                    .compactMap { $0["text"] as? String }.joined()
            }
            return
        }
        guard row["type"] as? String == "event_msg" else { return }
        let id = payload["turn_id"] as? String
        if type == "task_started", let id {
            if let resumedAt {
                guard let date = Self.timestamp(row), date.timeIntervalSince(resumedAt) >= -0.001 else { return }
                self.resumedAt = nil
            }
            if let turn, turn != id, firstEnd == nil { firstEnd = .aborted }
            starts += 1
            awaitNextTurn()
            turn = id
            return
        }
        guard let turn, id == nil || id == turn else { return }
        switch type {
        case "task_complete":
            let final = payload["last_agent_message"] as? String ?? answer ?? ""
            if !final.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                latestReply = final
                replyDirectory = cwd
            }
            completion = (turn, final)
            state = .done(final)
            if firstEnd == nil { firstEnd = state }
            self.turn = nil
        case "turn_aborted":
            state = .aborted
            if firstEnd == nil { firstEnd = state }
            self.turn = nil
        case "exec_approval_request", "apply_patch_approval_request", "request_user_input", "request_permissions":
            waitingCall = payload["call_id"] as? String
            state = .needsInput
        case "exec_command_begin", "patch_apply_begin", "user_input_response", "approval_response",
             "user_message", "request_user_input_response":
            if let waitingCall, let id = payload["call_id"] as? String, id != waitingCall { return }
            waitingCall = nil
            state = .working
        case "agent_message":
            if payload["phase"] as? String == "final_answer" { answer = payload["message"] as? String }
        default:
            break
        }
    }

    static func timestamp(_ row: [String: Any]) -> Date? {
        guard let stamp = row["timestamp"] as? String else { return nil }
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return parser.date(from: stamp) ?? ISO8601DateFormatter().date(from: stamp)
    }
}
