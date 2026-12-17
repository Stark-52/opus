import Foundation

struct MediaReplyAutoOpen {
    struct Request {
        let id = UUID()
        let session: String
        let text: String?
        let cwd: String
        let transcriptPath: String?

        func presentation(readTail: () -> Data?) -> ReplyPresentation? {
            var directory = cwd
            let answer: String?
            if let text {
                answer = text
            } else {
                // Older Claude hooks omit the answer. The drawer's usual fallback
                // to the preceding turn would reopen an already dismissed reply.
                answer = readTail().flatMap { data in
                    ReplyReader.lastReply(fromTranscriptTail: data, currentTurnOnly: true) { directory = $0 }
                }
            }
            guard let answer, !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            let presentation = ReplyPresentation(text: answer, cwd: directory)
            for case .media in presentation.rows { return presentation }
            return nil
        }
    }

    private enum Turn: Equatable {
        case claude(String)
        case codex(String, String)
    }

    private var finished: Turn?
    private var pending: Request?
    private var checking = false

    mutating func observe(_ event: OpusClaudeEvent, directory: String) {
        switch event.kind {
        case .sessionStarted:
            self = Self()
        case .promptSubmitted:
            finished = nil
            // A new prompt can change the transcript tail before a background pane is selected.
            if pending?.text == nil { dismiss() }
        default:
            // Stop and agent_completed can both report the same turn.
            guard ClaudeStateStore.nextActivity(current: .idle, event: event.kind) == .done else { return }
            record(.claude(event.sessionId), session: event.sessionId, text: event.lastAssistantMessage,
                   cwd: event.cwd.isEmpty ? directory : event.cwd, path: event.transcriptPath)
        }
    }

    mutating func observe(_ rollout: CodexRollout, session: String, directory: String) {
        guard let completion = rollout.completion else { return }
        record(.codex(session, completion.turn), session: session, text: completion.text,
               cwd: rollout.replyDirectory ?? directory, path: nil)
    }

    private mutating func record(_ turn: Turn, session: String, text: String?, cwd: String, path: String?) {
        if finished == turn {
            guard let pending, pending.text == nil, text != nil else { return }
        }
        finished = turn
        dismiss()
        guard text?.isEmpty != true else { return }
        pending = Request(session: session, text: text, cwd: cwd, transcriptPath: path)
    }

    mutating func dismiss() {
        pending = nil
        checking = false
    }

    mutating func begin(enabled: Bool, active: Bool, dockFree: Bool) -> Request? {
        guard enabled else { dismiss(); return nil }
        guard active, let pending else { return nil }
        guard dockFree else { dismiss(); return nil }
        guard !checking else { return nil }
        checking = true
        return pending
    }

    mutating func finish(_ request: Request, active: Bool, dockFree: Bool, hasMedia: Bool,
                         session: String?, enabled: Bool) -> Bool {
        guard pending?.id == request.id else { return false }
        guard session == request.session, enabled else { dismiss(); return false }
        checking = false
        if hasMedia && !active { return false }
        // A notification can beat both the transcript flush and the Stop payload.
        if !hasMedia && request.text == nil { finished = nil }
        dismiss()
        return hasMedia && dockFree
    }
}
