import Foundation
import OpusSecretsKit
import SwiftTerm

struct ReadingTurn {
    static let previewID = UInt64.max

    let id: UInt64
    var prompt: String
    var directory: String
    var notice = false
    var actions = 0
    var answer: ReplyPresentation?
    var revision = UUID()

    mutating func publish(_ text: String?) {
        guard let text, !text.isEmpty, text != answer?.text else { return }
        answer = ReplyPresentation(text: text, cwd: directory)
        revision = UUID()
    }
}

struct ReadingHistory {
    static let pageSize = 8
    static let pageCount = 3
    static let capacity = pageCount * pageSize
    enum Request {
        case latest, stay, older, newer

        var isPaging: Bool { self == .older || self == .newer }
    }

    let codex: Bool
    let directory: String
    private(set) var turns: [ReadingTurn] = []
    private(set) var activity: String?
    private(set) var offset: UInt64 = 0
    private(set) var hasNewer = false
    private var start: UInt64 = 0
    private var fileSize: UInt64 = 0
    private var inode: UInt64?
    private var pending: [String] = []
    private var unpublished = false
    private var userEvents = false
    private var rollout = CodexRollout()
    var hasOlder: Bool { start > 0 }

    init(codex: Bool, directory: String) {
        self.codex = codex
        self.directory = directory
    }

    private typealias Object = [String: Any]
    private struct Record {
        let position: UInt64
        let row: Object
        let prompt: String?
        let notice: Bool
        let starts: Bool

        init?(_ bytes: Data, at position: UInt64, codex: Bool) {
            guard let row = try? JSONSerialization.jsonObject(with: bytes) as? Object,
                  let type = row["type"] as? String else { return nil }
            self.position = position
            self.row = row
            if codex {
                guard let payload = row["payload"] as? Object else { return nil }
                let event = payload["type"] as? String ?? ""
                if type == "response_item" {
                    guard ["message", "function_call", "custom_tool_call"].contains(event) else { return nil }
                } else if type == "event_msg" {
                    guard ["task_started", "task_complete", "turn_aborted", "agent_message", "user_message"].contains(event) else { return nil }
                } else if type != "session_meta" && type != "turn_context" { return nil }
                starts = type == "event_msg" && payload["type"] as? String == "task_started"
                prompt = nil
                notice = false
            } else {
                guard type == "assistant" || type == "user", row["isSidechain"] as? Bool != true, row["isMeta"] as? Bool != true,
                      let message = row["message"] as? Object else { return nil }
                let content = message["content"]
                let blocks = content as? [Object] ?? []
                let typed = type == "user" && !blocks.contains { $0["type"] as? String == "tool_result" }
                let text = content as? String ?? blocks.compactMap { $0["text"] as? String }.joined(separator: "\n")
                let shown = typed ? ReadingHistory.shownPrompt(text, compacted: row["isCompactSummary"] as? Bool == true) : nil
                starts = shown != nil
                prompt = shown?.text
                notice = shown?.notice ?? false
            }
        }
    }

    /// What the person sees of a user record that opens a turn. Claude Code
    /// also writes background task reports, compaction summaries and the
    /// output of `!` commands as user records; only some of them open a turn.
    static func shownPrompt(_ text: String, compacted: Bool) -> (text: String, notice: Bool)? {
        if compacted { return ("Conversation résumée", true) }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("<") else { return (text, false) }
        func inner(_ tag: String) -> String? {
            guard let open = trimmed.range(of: "<\(tag)>"), let close = trimmed.range(of: "</\(tag)>"),
                  open.upperBound <= close.lowerBound else { return nil }
            return String(trimmed[open.upperBound..<close.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if trimmed.hasPrefix("<task-notification>") { return ("Tâche de fond terminée", true) }
        if trimmed.hasPrefix("<command-name>"), let name = inner("command-name") {
            let args = inner("command-args").map { $0.isEmpty ? "" : " " + $0 } ?? ""
            return (name + args, false)
        }
        if trimmed.hasPrefix("<bash-input>"), let command = inner("bash-input") { return ("! " + command, false) }
        if trimmed.hasPrefix("<bash-stdout>") || trimmed.hasPrefix("<bash-stderr>")
            || trimmed.hasPrefix("<local-command-stdout>") || trimmed.hasPrefix("<local-command-stderr>") { return nil }
        return (text, false)
    }

    // Stop exactly at a prompt so a tool result spanning a page boundary
    // can never detach the answer from its question.
    private mutating func page(_ file: FileHandle, before end: UInt64, count: Int) throws {
        var records: [Record] = []
        var cursor = end
        var fragment = Data()
        var remaining = count
        let lowerBound = offset
        scan: while cursor > lowerBound {
            let size = Int(min(cursor - lowerBound, 128 * 1024))
            cursor -= UInt64(size)
            try file.seek(toOffset: cursor)
            var data = try file.read(upToCount: size) ?? Data()
            // A writer may have flushed only part of the last JSON line.
            if offset == lowerBound {
                guard let nl = data.lastIndex(of: 10) else { continue }
                offset = cursor + UInt64(nl + 1)
                data = data.prefix(nl + 1)
            }
            data.append(fragment)
            let first = cursor == lowerBound ? 0 : (data.firstIndex(of: 10).map { $0 + 1 } ?? data.count)
            fragment = data.prefix(first)
            for line in data[first...].split(separator: 10).reversed() {
                let position = cursor + UInt64(line.startIndex)
                guard let record = Record(line, at: position, codex: codex) else { continue }
                records.append(record)
                if record.starts {
                    remaining -= 1
                    if remaining == 0 {
                        start = position
                        break scan
                    }
                }
            }
        }
        if remaining == 0 {
            turns.removeAll()
            pending = []
            unpublished = false
        }
        if codex && lowerBound == 0 && start > 0 { try readMetadata(file) }
        for record in records.reversed() { consume(record) }
    }

    // Resumed tabs can launch in a different directory. Older rollouts
    // sometimes give the working directory only in their first record.
    private mutating func readMetadata(_ file: FileHandle) throws {
        try file.seek(toOffset: 0)
        if let header = try file.read(upToCount: 65536), let end = header.firstIndex(of: 10),
           let meta = Record(header[..<end], at: 0, codex: true), meta.row["type"] as? String == "session_meta" {
            rollout.consume(meta.row)
        }
    }

    mutating func read(_ url: URL, request: Request = .latest, working: Bool, pageSize: Int = pageSize) throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var info = stat()
        guard fstat(file.fileDescriptor, &info) == 0 else { throw CocoaError(.fileReadUnknown) }
        let size = UInt64(info.st_size)
        if inode != info.st_ino || size < fileSize || (request == .latest && hasNewer) {
            self = ReadingHistory(codex: codex, directory: directory)
            inode = info.st_ino
        }
        fileSize = size
        let capacity = Self.pageCount * pageSize
        if offset == 0 || request == .latest {
            // After a long gap, decode at most a page of new turns.
            if size > offset { try page(file, before: size, count: pageSize) }
        } else {
            if request == .older && hasOlder {
                var history = ReadingHistory(codex: codex, directory: directory)
                try history.page(file, before: start, count: pageSize)
                history.finishClaude()
                turns.insert(contentsOf: history.turns, at: 0)
                start = history.start
                if turns.count > capacity {
                    offset = turns[capacity].id
                    if codex { rollout = CodexRollout(cwd: turns[capacity].directory) }
                    turns.removeLast(turns.count - capacity)
                    hasNewer = true
                    pending = []
                    unpublished = false
                }
            }
            if request == .newer || !hasNewer, size > offset {
                let limit = request == .newer ? turns.count + pageSize : capacity
                try append(file, until: size, limit: limit)
            }
        }
        if !working || hasNewer { finishClaude() }
        let keep = request == .latest ? pageSize : capacity
        if turns.count > keep {
            turns.removeFirst(turns.count - keep)
            start = turns[0].id
        }
    }

    // Stop before the next prompt. The cursor then doubles as the resume
    // point for scrolling down, even if the file grows while reading back.
    private mutating func append(_ file: FileHandle, until end: UInt64, limit: Int) throws {
        try file.seek(toOffset: offset)
        var data = Data()
        var cursor = offset
        hasNewer = false
        while cursor < end {
            guard let chunk = try file.read(upToCount: Int(min(end - cursor, 128 * 1024))), !chunk.isEmpty else { break }
            cursor += UInt64(chunk.count)
            data.append(chunk)
            guard let nl = data.lastIndex(of: 10) else { continue }
            for line in data[...nl].split(separator: 10) {
                guard let record = Record(line, at: offset + UInt64(line.startIndex), codex: codex) else { continue }
                if record.starts, turns.count >= limit {
                    offset = record.position
                    hasNewer = true
                    return
                }
                consume(record)
            }
            offset += UInt64(nl + 1)
            data = Data(data[(nl + 1)...])
        }
    }

    private mutating func finishClaude() {
        guard unpublished, !pending.isEmpty else { return }
        unpublished = false
        turns[turns.count - 1].publish(pending.joined(separator: "\n\n"))
    }

    private mutating func consume(_ record: Record) {
        let row = record.row
        if record.starts {
            finishClaude()
            pending = []
            userEvents = false
            activity = nil
            let prompt = SecretRedactor.redactCredentialPatterns(record.prompt ?? "")
            // The bridge keeps the first completion of a poll. History needs
            // only the working directory across task boundaries.
            if codex { rollout = CodexRollout(cwd: rollout.cwd) }
            let cwd = rollout.cwd ?? row["cwd"] as? String ?? directory
            var turn = ReadingTurn(id: record.position, prompt: prompt, directory: cwd)
            turn.notice = record.notice
            turns.append(turn)
        }
        if codex {
            let previousTurn = rollout.turn
            rollout.consume(row)
            guard let i = turns.indices.last, previousTurn != nil || rollout.turn != nil else { return }
            let payload = row["payload"] as? Object ?? [:]
            let type = payload["type"] as? String
            if row["type"] as? String == "event_msg", type == "user_message", let text = payload["message"] as? String {
                if !userEvents { turns[i].prompt = "" }
                userEvents = true
                addPrompt(text, to: i)
            } else if row["type"] as? String == "response_item" {
                if type == "message", !userEvents, payload["role"] as? String == "user",
                   let content = payload["content"] as? [Object] {
                    let text = content.filter { $0["type"] as? String == "input_text" }
                        .compactMap { $0["text"] as? String }.joined(separator: "\n")
                    if !text.hasPrefix("# AGENTS.md"), !text.hasPrefix("<environment_context>"),
                       !text.hasPrefix("<permissions instructions>") { addPrompt(text, to: i) }
                } else if type == "function_call" || type == "custom_tool_call" {
                    action(payload["name"] as? String, at: i)
                }
            }
            if type == "task_complete", rollout.turn == nil, let previousTurn,
               let completion = rollout.completion, completion.turn == previousTurn {
                turns[i].directory = rollout.replyDirectory ?? directory
                turns[i].publish(completion.text)
            }
            return
        }
        guard let i = turns.indices.last else { return }
        if row["type"] as? String == "assistant", let message = row["message"] as? Object,
                  let blocks = message["content"] as? [Object] {
            let tools = blocks.filter { $0["type"] as? String == "tool_use" }
            if !tools.isEmpty {
                pending = []
                for tool in tools { action(tool["name"] as? String, at: i) }
                if turns[i].answer != nil { turns[i].answer = nil; turns[i].revision = UUID() }
            } else {
                turns[i].directory = row["cwd"] as? String ?? turns[i].directory
                let texts = blocks.filter { $0["type"] as? String == "text" }
                    .compactMap { ($0["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                pending += texts
                if !texts.isEmpty { unpublished = true }
                if message["stop_reason"] as? String == "end_turn" { finishClaude() }
            }
        } else if !record.starts, row["type"] as? String == "user" {
            pending = []
        }
    }

    private mutating func addPrompt(_ text: String, to index: Int) {
        guard !text.isEmpty else { return }
        let prefix = turns[index].prompt.isEmpty ? "" : "\n"
        turns[index].prompt += prefix + SecretRedactor.redactCredentialPatterns(text)
        turns[index].revision = UUID()
    }

    private mutating func action(_ name: String?, at index: Int) {
        turns[index].actions += 1
        turns[index].revision = UUID()
        activity = name
    }
}

enum ReadingMode {
    static func isCommand(_ text: String) -> Bool {
        text.range(of: #"^/[\w-]+(?:\s|$)"#, options: .regularExpression) != nil
    }

    static func needsTerminal(_ terminal: TerminalView) -> Bool {
        needsTerminal(terminal.terminalContentSnapshot(region: .history(maximumScrollbackRows: 0)))
    }

    static func needsTerminal(_ screen: TerminalContentSnapshot?) -> Bool {
        guard let screen else { return false }
        return needsTerminal(screen.rows.suffix(14).map(\.text))
    }

    static func needsTerminal(_ lines: [String]) -> Bool {
        let bottom = lines.suffix(14).joined(separator: "\n").lowercased()
        let choice = bottom.contains("enter to select") || bottom.contains("enter to confirm")
            || bottom.contains("enter to submit") || bottom.contains("enter to accept")
        return (choice && (bottom.contains("esc") || bottom.contains("↑")))
            || bottom.contains("do you trust the contents of this directory")
            || bottom.contains("press enter to continue")
            || bottom.contains("enter to confirm") && bottom.contains("cancel")
            || bottom.contains("would you like to run the following command?")
            || bottom.contains("esc to cancel · tab to amend")
    }

    static func shouldRead(preferred: Bool, supported: Bool, activity: PaneActivity, picker: Bool) -> Bool {
        preferred && supported && activity != .needsInput && !picker
    }
}

@MainActor
final class ReadingFeed {
    private(set) var history: ReadingHistory
    private var busy = false
    private var pending: (working: Bool, request: ReadingHistory.Request)?
    let candidates: [URL]
    private var resolved: URL?
    var activity: String? { history.activity }

    init(candidates: [URL], codex: Bool, directory: String) {
        self.candidates = candidates
        history = ReadingHistory(codex: codex, directory: directory)
    }

    func update(working: Bool, request: ReadingHistory.Request, apply: @escaping (ReadingHistory) -> Void) {
        guard !busy else {
            pending = (working, request == .stay ? pending?.request ?? request : request)
            return
        }
        busy = true
        let previous = history
        DispatchQueue.global(qos: .utility).async { [weak self, candidates, resolved] in
            let file = resolved ?? candidates.first { FileManager.default.fileExists(atPath: $0.path) }
            var next = previous
            let result: ReadingHistory?
            do {
                guard let file else { throw CocoaError(.fileNoSuchFile) }
                try next.read(file, request: request, working: working)
                result = next
            } catch {
                result = nil
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy = false
                self.resolved = result == nil ? nil : file
                let pending = self.pending
                self.pending = nil
                // A poll finishing just as the user requests a page must not
                // evict the row they are reading or clear the loading label.
                let superseded = !previous.turns.isEmpty && (pending?.request.isPaging == true
                    || (request.isPaging && pending?.request == .latest))
                if !superseded {
                    if let result { self.history = result }
                    if request.isPaging || self.history.offset != previous.offset
                        || self.history.turns.first?.id != previous.turns.first?.id
                        || self.history.hasNewer != previous.hasNewer
                        || self.history.turns.last?.revision != previous.turns.last?.revision {
                        apply(self.history)
                    }
                }
                if let pending {
                    self.update(working: pending.working, request: pending.request, apply: apply)
                }
            }
        }
    }
}
