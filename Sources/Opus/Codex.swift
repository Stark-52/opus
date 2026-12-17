// Codex owns its conversation ids. A new interactive tab inherits its
// configuration, while an unattended launch has explicit permission limits.

import Foundation

enum CodexApproval: String, CaseIterable {
    case never
    case onRequest = "on-request"
    case untrusted
}

enum CodexSandbox: String, CaseIterable {
    case readOnly = "read-only"
    case workspaceWrite = "workspace-write"
}

enum CodexLaunch: Equatable {
    case interactive
    case resume(UUID?)
    case bridge(directory: String, write: Bool)

    /// A restart keeps the workspace but drops any per-task write grant.
    var restarted: CodexLaunch {
        if case .bridge(let directory, _) = self { return .bridge(directory: directory, write: false) }
        return .interactive
    }

    func launchDirectory(default directory: String) -> String {
        if case .bridge(let workspace, _) = self { return workspace }
        return directory
    }

    func command(directory: String, prompt: String? = nil,
                 approval: CodexApproval = .never, sandbox: CodexSandbox = .readOnly) -> String {
        let cwd = launchDirectory(default: directory)
        var command = "cd -- " + OpusPreferences.shellSingleQuoted(cwd) + " && exec codex"
        switch self {
        case .interactive:
            break
        case .resume(let id):
            command += " resume " + (id?.uuidString.lowercased() ?? "--all")
        case .bridge(_, let write):
            let effectiveSandbox: CodexSandbox = write ? .workspaceWrite : sandbox
            command += " --ask-for-approval \(approval.rawValue) --sandbox \(effectiveSandbox.rawValue)"
            if let prompt {
                command += " -- " + OpusPreferences.shellSingleQuoted(prompt.replacingOccurrences(of: "\0", with: ""))
            }
        }
        return command
    }
}
