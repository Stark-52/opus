// The TUI closes its rollout between appends. Match the launch to the
// first turn on disk, then keep the same file for the life of the tab.

import Foundation
import OpusBridgeKit

final class CodexRolloutLocator {
    private let root: URL
    private let directory: String
    private let start: Date
    private let calendar: Calendar
    private var task: String
    private var rejected = Set<URL>()
    private var file: URL?

    // Different tabs discover files on different utility queues. A matching
    // file belongs to just one live tab, even for two identical prompts.
    private static let lock = NSLock()
    private static var claimed = Set<URL>()

    static var sessionsRoot: URL {
        let home = ProcessInfo.processInfo.environment["CODEX_HOME"]
            .map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
        return home.appendingPathComponent("sessions")
    }

    init(directory: String, task: String, start: Date = Date(), root: URL = sessionsRoot) {
        self.directory = BridgeDirectory.resolve(directory) ?? directory
        self.task = task
        self.start = start
        self.root = root
        self.calendar = Calendar(identifier: .gregorian)
    }

    deinit {
        if let file {
            Self.lock.lock()
            Self.claimed.remove(file)
            Self.lock.unlock()
        }
    }

    /// The filename uses local time, the metadata an absolute timestamp.
    /// A launch just before midnight may create its file the following day.
    func find(now: Date = Date()) -> URL? {
        if let file { return file }
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.timeZone = calendar.timeZone
        stamp.dateFormat = "yyyy/MM/dd"
        var days = [stamp.string(from: start)]
        if !calendar.isDate(start, inSameDayAs: now) { days.append(stamp.string(from: now)) }
        stamp.dateFormat = "yyyy-MM-dd'T'HH-mm-ss"
        let earliest = "rollout-" + stamp.string(from: start)
        for day in days {
            let folder = root.appendingPathComponent(day)
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { continue }
            for name in names where name.hasPrefix("rollout-") && name.hasSuffix(".jsonl") && name >= earliest {
                let candidate = folder.appendingPathComponent(name)
                guard !rejected.contains(candidate) else { continue }
                switch inspect(candidate) {
                case .incomplete: continue
                case .other: rejected.insert(candidate)
                case .match:
                    Self.lock.lock()
                    let available = Self.claimed.insert(candidate).inserted
                    Self.lock.unlock()
                    guard available else { rejected.insert(candidate); continue }
                    file = candidate
                    rejected.removeAll()
                    task = ""
                    return candidate
                }
            }
        }
        return nil
    }

    private enum Match { case incomplete, other, match }

    private func matchesMetadata(_ meta: [String: Any], file: URL) -> Bool {
        guard meta["originator"] as? String == "codex-tui", meta["source"] is String,
              let id = meta["id"] as? String, UUID(uuidString: id) != nil,
              file.lastPathComponent.hasSuffix("-" + id + ".jsonl"),
              let cwd = meta["cwd"] as? String, BridgeDirectory.resolve(cwd) == directory,
              let timestamp = meta["timestamp"] as? String else { return false }
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = parser.date(from: timestamp) ?? ISO8601DateFormatter().date(from: timestamp) else { return false }
        // Codex records milliseconds, while Date can resolve a fraction of one.
        return date.timeIntervalSince(start) >= -0.001
    }

    /// Stop at the task or the end of the first turn. Instructions and
    /// environment context can precede the task as separate user messages.
    private func inspect(_ file: URL) -> Match {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return .incomplete }
        defer { try? handle.close() }
        var pending = Data()
        var metadata = false
        var started = false
        while let chunk = try? handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
            pending.append(chunk)
            while let newline = pending.firstIndex(of: 10) {
                let line = pending[..<newline]
                pending.removeSubrange(...newline)
                guard let row = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      let payload = row["payload"] as? [String: Any] else { continue }
                let type = row["type"] as? String
                if !metadata {
                    guard type == "session_meta", matchesMetadata(payload, file: file) else { return .other }
                    metadata = true
                } else if type == "event_msg" {
                    switch payload["type"] as? String {
                    case "task_started":
                        if started { return .other }
                        started = true
                    case "task_complete", "turn_aborted": return .other
                    default: break
                    }
                } else if started, type == "response_item", payload["type"] as? String == "message",
                          payload["role"] as? String == "user", let parts = payload["content"] as? [[String: Any]],
                          parts.count == 1, parts[0]["type"] as? String == "input_text",
                          parts[0]["text"] as? String == task {
                    return .match
                }
            }
        }
        return .incomplete
    }
}
