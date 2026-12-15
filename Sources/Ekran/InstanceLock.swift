import AppKit
import EkranCore

/// Decides which Ekran process is *the* instance: an exclusive `flock` on Application Support/Ekran/instance.lock,
/// held for the life of the process. The kernel releases it when the process exits or crashes, so there is no stale
/// state, and two copies launched at the same moment cannot both decide to quit (or both keep running).
final class InstanceLock {
    enum Outcome {
        /// This process is the instance (keep the lock alive for the process lifetime).
        case acquired(InstanceLock)
        /// Another Ekran process holds the lock.
        case heldByAnotherInstance
    }

    enum LockStatus: Equatable {
        /// An Ekran app instance holds the exclusive lock (its live PID, or nil while the PID is momentarily mid-write).
        case held(pid_t?)
        /// No Ekran app instance holds the lock (missing file or `F_GETLK` reported `F_UNLCK`).
        case notHeld
        /// The lock file could not be opened or inspected (permissions, symlink, non-regular file, filesystem error).
        case unavailable
    }

    private let fd: Int32

    private init(fd: Int32) {
        self.fd = fd
    }

    deinit {
        if fd >= 0 { close(fd) }
    }

    static func acquire() -> Outcome {
        let path = AppPaths.file("instance.lock").path
        // O_CLOEXEC: helper processes we spawn (osascript, open, …) must never inherit the lock.
        let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else {
            Log.warning("app", "Could not open \(path) (errno \(errno)); falling back to the running-application check")
            return fallbackCheck()
        }
        var lockResult: Int32
        repeat {
            lockResult = flock(fd, LOCK_EX | LOCK_NB)
        } while lockResult < 0 && errno == EINTR
        if lockResult == 0 {
            // Best-effort 0600 after taking the lock so an unusual umask cannot leave instance.lock unwritable.
            _ = Darwin.fchmod(fd, mode_t(0o600))
            // Write the newline-terminated PID before truncating to its length, so concurrent readers never observe
            // an empty file window between ftruncate(0) and pwrite.
            let pid = "\(getpid())\n"
            let length = pid.utf8.count
            let written = pid.withCString { cstr -> Int in
                var total = 0
                while total < length {
                    let n = pwrite(fd, cstr.advanced(by: total), length - total, off_t(total))
                    if n < 0 {
                        if errno == EINTR { continue }
                        return total
                    }
                    if n == 0 { return total }
                    total += n
                }
                return total
            }
            if written == length {
                _ = ftruncate(fd, off_t(length))
            } else {
                _ = ftruncate(fd, 0)
            }
            return .acquired(InstanceLock(fd: fd))
        }
        let error = errno
        close(fd)
        if error == EWOULDBLOCK { return .heldByAnotherInstance }
        Log.warning("app", "Could not lock \(path) (errno \(error)); falling back to the running-application check")
        return fallbackCheck()
    }

    /// Non-blocking, non-locking inspection of `instance.lock` for the CLI. Opens `O_RDWR` without `O_CREAT` or
    /// `O_TRUNC` so it never creates or modifies the file while matching `acquire()`'s writability requirement, and
    /// probes with `fcntl(F_GETLK)` so it never contends with a launching Ekran's `flock(LOCK_EX)`.
    static func lockStatus() -> LockStatus {
        let path = AppPaths.file("instance.lock").path
        let fd = Darwin.open(path, O_RDWR | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        if fd < 0 {
            return errno == ENOENT ? .notHeld : .unavailable
        }
        defer { _ = Darwin.close(fd) }

        var info = stat()
        guard Darwin.fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            return .unavailable
        }

        var fl = Darwin.flock(l_start: 0, l_len: 0, l_pid: 0, l_type: Int16(F_RDLCK), l_whence: Int16(SEEK_SET))
        var probeResult: Int32
        repeat {
            probeResult = withUnsafeMutablePointer(to: &fl) { Darwin.fcntl(fd, F_GETLK, $0) }
        } while probeResult < 0 && errno == EINTR
        guard probeResult >= 0 else {
            return .unavailable
        }
        if fl.l_type == Int16(F_UNLCK) {
            return .notHeld
        }
        if fl.l_pid > 0 {
            return isLiveOtherProcess(fl.l_pid) ? .held(fl.l_pid) : .held(nil)
        }

        // macOS reports l_pid == -1 for flock(2) holders, so read the PID written by acquire().
        var buffer = [UInt8](repeating: 0, count: 64)
        var n: Int
        repeat {
            n = Darwin.pread(fd, &buffer, buffer.count, 0)
        } while n < 0 && errno == EINTR
        guard n > 0,
              let text = String(bytes: buffer.prefix(n), encoding: .utf8),
              let newline = text.firstIndex(of: "\n"),
              let pid = pid_t(text[..<newline].trimmingCharacters(in: .whitespacesAndNewlines)),
              isLiveOtherProcess(pid) else {
            return .held(nil)
        }
        return .held(pid)
    }

    /// Rejects self and dead/stale PIDs (e.g. a prior instance's PID read during the window between `flock` and
    /// `pwrite`), mapping them to `.held(nil)` so the CLI waits instead of reporting a false restart.
    private static func isLiveOtherProcess(_ pid: pid_t) -> Bool {
        guard pid > 0, pid != getpid() else { return false }
        return Darwin.kill(pid, 0) == 0 || errno == EPERM
    }

    /// Used only when the lock file cannot be used at all: an older instance (by launch date, then PID) wins.
    private static func fallbackCheck() -> Outcome {
        let me = NSRunningApplication.current
        let bundleID = Bundle.main.bundleIdentifier ?? EkranApp.bundleIdentifier
        let olderInstanceExists = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).contains { other in
            guard other.processIdentifier != me.processIdentifier, !other.isTerminated else { return false }
            switch (other.launchDate, me.launchDate) {
            case let (theirs?, mine?) where theirs != mine: return theirs < mine
            default: return other.processIdentifier < me.processIdentifier
            }
        }
        return olderInstanceExists ? .heldByAnotherInstance : .acquired(InstanceLock(fd: -1))
    }
}
