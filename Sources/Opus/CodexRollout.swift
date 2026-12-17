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
    private var turn: String?
    private var answer: String?
    private var partial = Data()
    private var offset: UInt64 = 0
    private var inode: ino_t?

    /// A follow-up reserves the pane before its Return reaches the PTY.
    /// No earlier completion can satisfy it, even if a line was split.
    mutating func awaitNextTurn() {
        turn = nil
        answer = nil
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
        guard let row = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let payload = row["payload"] as? [String: Any],
              let type = payload["type"] as? String else { return }
        if row["type"] as? String == "response_item" {
            if turn != nil, type == "message", payload["role"] as? String == "assistant",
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
            awaitNextTurn()
            turn = id
            return
        }
        guard let turn, id == nil || id == turn else { return }
        switch type {
        case "task_complete":
            state = .done(payload["last_agent_message"] as? String ?? answer ?? "")
            self.turn = nil
        case "turn_aborted":
            state = .aborted
            self.turn = nil
        case "exec_approval_request", "apply_patch_approval_request", "request_user_input":
            state = .needsInput
        case "agent_message":
            if payload["phase"] as? String == "final_answer" { answer = payload["message"] as? String }
        default:
            break
        }
    }
}
