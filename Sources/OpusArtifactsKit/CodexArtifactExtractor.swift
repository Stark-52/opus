import Foundation

public struct CodexArtifactExtractor {
    public private(set) var cwd: String
    private var pending: [String: [ArtifactCandidate]] = [:]

    public init(cwd: String) { self.cwd = cwd }

    public mutating func candidates(fromLine line: Data) -> [ArtifactCandidate] {
        guard let row = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let payload = row["payload"] as? [String: Any],
              let kind = row["type"] as? String else { return [] }
        if kind == "session_meta" || kind == "turn_context" {
            if let path = payload["cwd"] as? String, path.hasPrefix("/") { cwd = path }
            return []
        }
        guard let type = payload["type"] as? String else { return [] }
        let date = (row["timestamp"] as? String).flatMap(TranscriptArtifactExtractor.parseTimestamp)
        let base = cwd
        func message(_ text: String?) -> [ArtifactCandidate] {
            guard let text else { return [] }
            return TranscriptArtifactExtractor.scanText(text, cwd: base, timestamp: date)
        }
        func files(_ paths: [String], in directory: String) -> [ArtifactCandidate] {
            paths.map { ArtifactCandidate(payload: .path($0), cwd: directory, timestamp: date, filesOnly: true) }
        }
        func command(_ value: Any?, directory: String?) -> [ArtifactCandidate] {
            let folder = directory.map { PathDetector.resolvePath($0, cwd: base) } ?? base
            let parts = value as? [String] ?? [value as? String ?? ""]
            return files(parts.flatMap { TextArtifactScanner.paths(in: $0) + LocalReference.explicitPaths(in: $0) }, in: folder)
        }
        if kind == "event_msg" {
            switch type {
            case "agent_message": return message(payload["message"] as? String)
            case "turn_aborted", "task_started":
                pending.removeAll()
                return []
            case "task_complete":
                defer { pending.removeAll() }
                return pending.values.flatMap { $0 } + message(payload["last_agent_message"] as? String)
            case "exec_command_end": return command(payload["command"], directory: payload["cwd"] as? String)
            case "patch_apply_end":
                guard payload["success"] as? Bool != false,
                      let changes = payload["changes"] as? [String: Any] else { return [] }
                return files(changes.keys.sorted(), in: base)
            default: return []
            }
        }
        guard kind == "response_item" else { return [] }
        let call = payload["call_id"] as? String
        if let call, ["function_call_output", "custom_tool_call_output"].contains(type) {
            return pending.removeValue(forKey: call) ?? []
        }
        if type == "message", payload["role"] as? String == "assistant",
           let content = payload["content"] as? [[String: Any]] {
            return content.filter { $0["type"] as? String == "output_text" }.flatMap { message($0["text"] as? String) }
        }
        guard ["function_call", "custom_tool_call"].contains(type),
              let name = payload["name"] as? String else { return [] }
        let raw = payload["arguments"] ?? payload["input"]
        let text = raw as? String ?? ""
        let args = raw as? [String: Any] ?? (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
        let candidates: [ArtifactCandidate]
        if name == "apply_patch" {
            // Patch bodies may contain entire files, including unrelated paths.
            let patch = args?["patch"] as? String ?? args?["input"] as? String ?? text
            let paths = patch.split(whereSeparator: \.isNewline).compactMap { line -> String? in
                for prefix in ["*** Add File: ", "*** Update File: ", "*** Move to: "] where line.hasPrefix(prefix) {
                    return String(line.dropFirst(prefix.count))
                }
                return nil
            }
            candidates = files(paths, in: base)
        } else {
            guard ["exec_command", "shell", "shell_command"].contains(name) else { return [] }
            candidates = command(args?["cmd"] ?? args?["command"] ?? text, directory: args?["workdir"] as? String)
        }
        // A live read can reach the call before it has created its output.
        if let call { pending[call] = candidates }
        return candidates
    }
}
