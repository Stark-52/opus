// ProcessParentLookup — the one hop `ProcessAncestry` cannot do for itself.
//
// Kept out of OpusArtifactsKit because `sysctl` is the whole implementation,
// and keeping it out is what lets the ancestry walk be tested against a
// constructed tree instead of against whatever happens to be running on the
// machine. It sits in the bridge kit so that opus-attach can use it too.

import Foundation
import Darwin

public enum ProcessParentLookup {
    /// The parent pid of `pid`, or nil when the process is gone, is not ours
    /// to inspect, or the call fails. Callers treat nil as "stop walking",
    /// which is the safe reading: a hook we cannot attribute is dropped
    /// rather than attributed to the wrong pane.
    public static func parent(of pid: Int32) -> Int32? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        let result = mib.withUnsafeMutableBufferPointer { buffer -> Int32 in
            sysctl(buffer.baseAddress, u_int(buffer.count), &info, &size, nil, 0)
        }
        // A zero size means the pid exists in the table but nothing was
        // written, which is indistinguishable from "gone" for our purposes.
        guard result == 0, size > 0 else { return nil }
        let ppid = info.kp_eproc.e_ppid
        return ppid > 0 ? ppid : nil
    }

    /// The parents of `pid`, nearest first, up to but excluding launchd.
    public static func ancestors(of pid: Int32, limit: Int = 32) -> [Int32] {
        var chain: [Int32] = []
        var current = pid
        while chain.count < limit, let parent = parent(of: current), parent > 1, !chain.contains(parent) {
            chain.append(parent)
            current = parent
        }
        return chain
    }
}
