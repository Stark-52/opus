// One delegated PTY, one rollout cursor. Only pending requests keep a
// poll going. An idle tab is caught up from disk before a reply or paste.

import Foundation
import OpusBridgeKit

final class CodexBridge {
    typealias Reply = BridgeServer.Reply
    private let record: (URL, String) -> Void
    private var pollScheduled = false
    private let session: String
    private let locate: () -> URL?
    private var file: URL?
    private var rollout = CodexRollout()
    private var waiters: [Reply] = []
    private var requests: [(submit: (() -> Bool)?, wait: Bool, reply: Reply)] = []
    private var reading = false
    private var stopped = false
    private var submitted = Date()

    init(session: String, record: @escaping (URL, String) -> Void = CodexBridge.remember,
         locate: @escaping () -> URL?) {
        self.record = record
        self.session = session
        self.locate = locate
    }

    func start(reply: @escaping Reply) {
        accept(reply)
        refresh()
    }

    /// The submit closure rechecks focus and process identity on the main
    /// queue, after the file read. Only a completed or aborted turn is idle.
    func request(wait: Bool, submit: (() -> Bool)? = nil, reply: @escaping Reply) {
        requests.append((submit, wait, reply))
        refresh()
    }

    func stop() {
        stopped = true
        finish(BridgeMessage(kind: .error, session: session, message: "Codex session ended."))
    }

    private func accept(_ reply: @escaping Reply) {
        waiters.append(reply)
        reply(BridgeMessage(kind: .accepted, session: session))
    }

    private func finish(_ message: BridgeMessage) {
        let callbacks = waiters + requests.map(\.reply)
        waiters.removeAll()
        requests.removeAll()
        callbacks.forEach { $0(message) }
    }

    private func refresh() {
        guard !stopped, !reading else { return }
        reading = true
        let cursor = rollout
        let known = file
        let checkingSubmission = requests.contains { $0.submit != nil }
        DispatchQueue.global(qos: .utility).async { [locate, weak self] in
            let current = known ?? locate()
            let result = Result { () -> CodexRollout in
                var next = cursor
                if let current { try next.read(current) }
                return next
            }
            DispatchQueue.main.async {
                guard let self, !self.stopped else { return }
                self.reading = false
                guard case .success(let next) = result else {
                    self.finish(BridgeMessage(kind: .error, session: self.session, message: "Cannot read Codex rollout."))
                    return
                }
                if self.file == nil, let current {
                    self.file = current
                    self.record(current, self.session)
                }
                self.rollout = next
                // If the request arrived during a poll, catch up with any
                // turn that started after the poll read the last line.
                if !checkingSubmission && self.requests.contains(where: { $0.submit != nil }) {
                    self.refresh()
                } else {
                    self.respond()
                }
            }
        }
    }

    private func respond() {
        // Startup dialogs and a paste that never submitted have no turn
        // events. Release the waiters and let a later reply catch up.
        if rollout.awaitingStart, Date().timeIntervalSince(submitted) > 15 {
            finish(BridgeMessage(kind: .needsInput, session: session,
                                 message: "No turn recorded. Check Codex startup, trust and input in the tab."))
            return
        }
        let message = Self.message(rollout.state, session: session)
        if let message {
            let waiting = waiters
            waiters.removeAll()
            waiting.forEach { $0(message) }
        }
        let pending = requests
        requests.removeAll()
        for request in pending {
            let latest = Self.message(rollout.state, session: session)
            if let submit = request.submit {
                guard latest != nil, rollout.state != .needsInput else {
                    request.reply(BridgeMessage(kind: .error, session: session, message: "Codex is not idle."))
                    continue
                }
                guard submit() else {
                    request.reply(BridgeMessage(kind: .error, session: session,
                                                message: "Codex tab changed or has keyboard focus."))
                    continue
                }
                submitted = Date()
                rollout.awaitNextTurn()
                accept(request.reply)
            } else if let latest {
                request.reply(latest)
            } else if request.wait {
                accept(request.reply)
            } else {
                request.reply(BridgeMessage(kind: .working, session: session))
            }
        }
        guard !waiters.isEmpty else { return }
        guard !pollScheduled else { return }
        pollScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self else { return }
            self.pollScheduled = false
            guard !self.waiters.isEmpty else { return }
            self.refresh()
        }
    }

    static func message(_ state: CodexRollout.State, session: String) -> BridgeMessage? {
        switch state {
        case .working: return nil
        case .done(let text): return BridgeMessage(kind: .done, session: session, reply: text)
        case .aborted: return BridgeMessage(kind: .error, session: session, message: "Codex turn interrupted.")
        case .needsInput: return BridgeMessage(kind: .needsInput, session: session, message: "Check the Codex tab.")
        }
    }

    // The bridge id is available immediately, before Codex assigns a thread.
    // Keep only file references, never a copy of the conversation.
    private static let key = "opus.codexRollouts"

    static func resumeID(_ session: String) -> UUID? {
        if let id = UUID(uuidString: session) { return id }
        guard let file = remembered(session) else { return nil }
        return UUID(uuidString: String(file.deletingPathExtension().lastPathComponent.suffix(36)))
    }

    private static func remembered(_ session: String) -> URL? {
        let entries = UserDefaults.standard.array(forKey: key) as? [[String: String]] ?? []
        guard let path = entries.first(where: { $0["session"] == session })?["path"] else { return nil }
        return URL(fileURLWithPath: path)
    }

    private static func remember(_ file: URL, session: String) {
        let entries = UserDefaults.standard.array(forKey: key) as? [[String: String]] ?? []
        UserDefaults.standard.set([["session": session, "path": file.path]] + entries.prefix(99), forKey: key)
    }

    static func readClosed(_ session: String, reply: @escaping Reply) {
        DispatchQueue.global(qos: .utility).async {
            var cursor = CodexRollout()
            guard let file = remembered(session), (try? cursor.read(file)) != nil,
                  let final = message(cursor.state, session: session) else {
                return reply(BridgeMessage(kind: .error, session: session, message: "No completed Codex turn."))
            }
            reply(final)
        }
    }
}
