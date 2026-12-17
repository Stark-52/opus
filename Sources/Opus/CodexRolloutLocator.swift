// The TUI closes its rollout between appends. Match the launch to the
// first turn on disk, then keep the same file for the life of the tab.

import Foundation
import CoreServices
import OpusBridgeKit

final class CodexRolloutLocator {
    private let root: URL
    private let directory: String
    private let start: Date
    private let calendar: Calendar
    private var task: String?
    private let resume: UUID?
    private var picker: ResumeChanges?
    private let ticket = UUID()
    private static var pending = [UUID: (directory: String, start: Date, task: String)]()
    private var explicitFile: URL?
    private var searchedHistory = false
    private var claimKey: URL?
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

    init(directory: String, task: String? = nil, resume: UUID? = nil, picker: Bool = false,
         start: Date = Date(), root: URL = sessionsRoot) {
        self.resume = resume
        self.directory = BridgeDirectory.resolve(directory) ?? directory
        self.task = task
        self.start = start
        self.root = root
        self.calendar = Calendar(identifier: .gregorian)
        if let task {
            Self.lock.lock()
            Self.pending[ticket] = (self.directory, start, task)
            Self.lock.unlock()
        }
        if picker { self.picker = ResumeChanges(root: root) }
    }

    deinit {
        Self.lock.lock()
        Self.pending[ticket] = nil
        if let claimKey { Self.claimed.remove(claimKey) }
        Self.lock.unlock()
    }

    private func claim(_ url: URL) -> URL? {
        let key = url.resolvingSymlinksInPath()
        Self.lock.lock()
        let available = Self.claimed.insert(key).inserted
        if available { Self.pending[ticket] = nil }
        Self.lock.unlock()
        guard available else { return nil }
        claimKey = key
        file = url
        task = nil
        rejected.removeAll()
        picker = nil
        return url
    }

    private func existingThread(_ id: UUID) -> URL? {
        if let explicitFile { return explicitFile }
        let suffix = "-" + id.uuidString.lowercased() + ".jsonl"
        let fm = FileManager.default
        // UUIDv7 carries the creation date. Check adjacent days for changes
        // of time zone before falling back to filenames for older UUIDs.
        let hex = id.uuidString.replacingOccurrences(of: "-", with: "")
        if hex.dropFirst(12).first == "7", let ms = UInt64(hex.prefix(12), radix: 16) {
            let stamp = DateFormatter()
            stamp.locale = Locale(identifier: "en_US_POSIX")
            stamp.dateFormat = "yyyy/MM/dd"
            for days in [0, -1, 1] {
                let date = Date(timeIntervalSince1970: Double(ms) / 1000 + Double(days * 86400))
                let folder = root.appendingPathComponent(stamp.string(from: date))
                if let name = (try? fm.contentsOfDirectory(atPath: folder.path))?.first(where: { $0.hasSuffix(suffix) }) {
                    return folder.appendingPathComponent(name)
                }
            }
        }
        guard !searchedHistory else { return nil }
        searchedHistory = true
        let files = fm.enumerator(at: root, includingPropertiesForKeys: [], options: [.skipsHiddenFiles])
        while let url = files?.nextObject() as? URL {
            if url.lastPathComponent.hasSuffix(suffix) { return url }
        }
        return nil
    }

    func picked(_ url: URL) -> URL? {
        guard file == nil, url.lastPathComponent.hasPrefix("rollout-"), url.pathExtension == "jsonl",
              case .match = inspect(url, existing: true) else { return nil }
        var cursor = CodexRollout(resumedAt: start)
        guard (try? cursor.read(url)) != nil, cursor.starts > 0 else { return nil }
        return claim(url)
    }

    /// The filename uses local time, the metadata an absolute timestamp.
    /// A launch just before midnight may create its file the following day.
    func find(now: Date = Date()) -> URL? {
        if let file { return file }
        if let resume {
            guard let url = existingThread(resume) else { return nil }
            explicitFile = url
            guard case .match = inspect(url, existing: true) else { return nil }
            return claim(url)
        }
        if let picker {
            for url in picker.take() {
                if let match = picked(url) { return match }
            }
            return nil
        }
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
            for name in names.sorted() where name.hasPrefix("rollout-") && name.hasSuffix(".jsonl") && name >= earliest {
                let candidate = folder.appendingPathComponent(name)
                guard !rejected.contains(candidate) else { continue }
                switch inspect(candidate) {
                case .incomplete: continue
                case .other: rejected.insert(candidate)
                case .match:
                    if let match = claim(candidate) { return match }
                    rejected.insert(candidate)
                }
            }
        }
        return nil
    }

    private enum Match { case incomplete, other, match }

    /// Stop at the task or the end of the first turn. Instructions and
    /// environment context can precede the task as separate user messages.
    private func inspect(_ file: URL, existing: Bool = false) -> Match {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return .incomplete }
        defer { try? handle.close() }
        var pending = Data()
        var metadata = false
        var reserved = Set<String>()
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
                    guard type == "session_meta", let id = payload["id"] as? String, UUID(uuidString: id) != nil,
                          file.lastPathComponent.hasSuffix("-" + id + ".jsonl"),
                          let date = CodexRollout.timestamp(payload) else { return .other }
                    if existing {
                        return resume != nil || date < start ? .match : .other
                    }
                    guard payload["originator"] as? String == "codex-tui",
                          let cwd = payload["cwd"] as? String, BridgeDirectory.resolve(cwd) == directory,
                          date.timeIntervalSince(start) >= -0.001 else { return .other }
                    if task == nil {
                        // A manual tab can poll before the delegated tab whose
                        // more specific prompt match owns this file.
                        Self.lock.lock()
                        reserved = Set(Self.pending.values.filter {
                            $0.directory == directory && date.timeIntervalSince($0.start) >= -0.001
                        }.map(\.task))
                        Self.lock.unlock()
                        if reserved.isEmpty { return .match }
                    }
                    metadata = true
                } else if type == "event_msg" {
                    switch payload["type"] as? String {
                    case "task_started":
                        if started { return task == nil ? .match : .other }
                        started = true
                    case "user_message" where task == nil:
                        if let message = payload["message"] as? String {
                            return reserved.contains(message) ? .other : .match
                        }
                    case "task_complete", "turn_aborted": return task == nil ? .match : .other
                    default: break
                    }
                } else if started, type == "response_item", payload["type"] as? String == "message",
                          payload["role"] as? String == "user", let parts = payload["content"] as? [[String: Any]],
                          parts.count == 1, parts[0]["type"] as? String == "input_text",
                          let text = parts[0]["text"] as? String {
                    if text == task { return .match }
                    if reserved.contains(text) { return .other }
                }
            }
        }
        return .incomplete
    }
}

// The native resume picker never reports its selected UUID to the parent.
// Watch appends across day folders only until an old thread starts a turn.
private final class ResumeChanges {
    private final class Buffer {
        let lock = NSLock()
        var urls: [URL] = []
    }

    private let buffer = Buffer()
    private var stream: FSEventStreamRef?

    init(root: URL) {
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(buffer).toOpaque(),
                                           retain: { pointer in
            guard let pointer else { return nil }
            return UnsafeRawPointer(Unmanaged<Buffer>.fromOpaque(pointer).retain().toOpaque())
        }, release: { pointer in
            if let pointer { Unmanaged<Buffer>.fromOpaque(pointer).release() }
        }, copyDescription: nil)
        stream = FSEventStreamCreate(nil, { _, info, count, paths, _, _ in
            guard let info else { return }
            let buffer = Unmanaged<Buffer>.fromOpaque(info).takeUnretainedValue()
            let names = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
            buffer.lock.lock()
            defer { buffer.lock.unlock() }
            for i in 0..<count {
                let url = URL(fileURLWithPath: String(cString: names[i]))
                if url.pathExtension == "jsonl", !buffer.urls.contains(url) { buffer.urls.append(url) }
            }
        }, &context, [root.path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.2,
        FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents))
        if let stream {
            FSEventStreamSetDispatchQueue(stream, DispatchQueue.global(qos: .utility))
            FSEventStreamStart(stream)
        }
    }

    func take() -> [URL] {
        buffer.lock.lock()
        defer { buffer.lock.unlock() }
        let urls = buffer.urls
        buffer.urls.removeAll()
        return urls
    }

    deinit {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }
}
