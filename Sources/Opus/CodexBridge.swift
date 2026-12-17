import Foundation
import OpusBridgeKit

final class CodexBridge {
    typealias Reply = BridgeServer.Reply
    private let record: (URL, String) -> Void
    private var pollScheduled = false
    private let session: String
    private var locate: () -> URL?
    private(set) var file: URL?
    var onRolloutChange: (() -> Void)?
    private(set) var rollout: CodexRollout
    private(set) var activity: PaneActivity = .idle
    private var waiters: [Reply] = []
    private var requests: [(submit: (() -> Bool)?, wait: Bool, reply: Reply)] = []
    private var reading = false
    private var stopped = false
    private var delegated = false
    private var submitted = Date()

    var onActivity: (() -> Void)?

    func markSeen() {
        if activity == .done { activity = .idle }
    }

    private func publish(_ next: PaneActivity) {
        guard activity != next else { return }
        activity = next
        onActivity?()
    }

    func monitor() { refresh() }

    init(session: String, resumedAt: Date? = nil, record: @escaping (URL, String) -> Void = CodexBridge.remember,
         locate: @escaping () -> URL?) {
        rollout = CodexRollout(resumedAt: resumedAt)
        self.record = record
        self.session = session
        self.locate = locate
    }

    func start(reply: @escaping Reply) {
        delegated = true
        accept(reply)
        refresh()
    }

    /// The submit closure rechecks focus and process identity on the main
    /// queue, after the file read.
    func request(wait: Bool, submit: (() -> Bool)? = nil, reply: @escaping Reply) {
        requests.append((submit, wait, reply))
        refresh()
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        locate = { nil }
        publish(.idle)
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
                    self.schedulePoll()
                    return
                }
                if self.file == nil, let current {
                    self.file = current
                    if self.delegated { self.record(current, self.session) }
                }
                let changed = self.rollout.activity != next.activity || self.rollout.starts != next.starts
                self.rollout = next
                if cursor.offset != next.offset { self.onRolloutChange?() }
                if changed { self.publish(next.activity) }
                // A manual next prompt can arrive within the same poll.
                if let end = next.firstEnd, let message = Self.message(end, session: self.session) {
                    self.answerWaiters(message)
                }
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

    private func answerWaiters(_ message: BridgeMessage) {
        let waiting = waiters
        waiters.removeAll()
        waiting.forEach { $0(message) }
    }

    private func respond() {
        defer { schedulePoll() }
        // Startup dialogs and a paste that never submitted have no turn
        // events. Release the waiters and let a later reply catch up.
        if !waiters.isEmpty || !requests.isEmpty, rollout.awaitingStart, Date().timeIntervalSince(submitted) > 15 {
            finish(BridgeMessage(kind: .needsInput, session: session,
                                 message: "No turn recorded. Check Codex startup, trust and input in the tab."))
            return
        }
        let message = Self.message(rollout.state, session: session)
        if let message { answerWaiters(message) }
        let pending = requests
        requests.removeAll()
        for request in pending {
            let latest = Self.message(rollout.state, session: session)
            if let submit = request.submit {
                guard !rollout.awaitingStart, rollout.state != .needsInput else {
                    request.reply(BridgeMessage(kind: .error, session: session, message: "Codex is starting or waiting for input."))
                    continue
                }
                guard submit() else {
                    request.reply(BridgeMessage(kind: .error, session: session,
                                                message: "Codex tab changed or has keyboard focus."))
                    continue
                }
                // Steering ends with the turn already running. Resetting its
                // id here would discard the only completion both callers get.
                if rollout.state != .working {
                    submitted = Date()
                    rollout.awaitNextTurn()
                    publish(.idle)
                }
                accept(request.reply)
            } else if let latest {
                request.reply(latest)
            } else if request.wait {
                accept(request.reply)
            } else {
                request.reply(BridgeMessage(kind: .working, session: session))
            }
        }
    }

    private func schedulePoll() {
        guard !stopped, onActivity != nil || !waiters.isEmpty else { return }
        guard !pollScheduled else { return }
        pollScheduled = true
        let delay = waiters.isEmpty && rollout.activity != .working ? 1.0 : 0.4
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.pollScheduled = false
            guard self.onActivity != nil || !self.waiters.isEmpty else { return }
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
