import Darwin
import Foundation

/// Synchronous, crash-safe disk marker (`sleep-disabled.flag`) and cross-process lock path
/// (`pmset-sleep.lock`) backing `pmset -a disablesleep` durability across `SIGKILL` (R2-1 / R3-1).
struct SleepDisableMarkerStore: Sendable {
    static let defaultDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Crisper", isDirectory: true)
    static let `default` = SleepDisableMarkerStore(directory: defaultDirectory)

    let directory: URL
    var markerURL: URL { directory.appendingPathComponent("sleep-disabled.flag") }
    var lockURL: URL { directory.appendingPathComponent("pmset-sleep.lock") }

    init(directory: URL = SleepDisableMarkerStore.defaultDirectory) {
        self.directory = directory
    }

    func markerExists() -> Bool {
        FileManager.default.fileExists(atPath: markerURL.path)
    }

    /// Atomically writes and fsyncs `sleep-disabled.flag` (`write` + `F_FULLFSYNC`/`fsync` +
    /// atomic `rename` + parent dir `F_FULLFSYNC`/`fsync`) BEFORE `pmset -a disablesleep 1`.
    /// Returns `true` ONLY when every durability step succeeds (R3-1).
    func markEnabled() -> Bool {
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            return false
        }
        let tmpPath = directory.appendingPathComponent(".sleep-disabled.\(UUID().uuidString).tmp").path
        let fd = Darwin.open(tmpPath, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { return false }
        let payload: [UInt8] = Array("1\n".utf8)
        let wroteAll = writeAllBytes(payload, to: fd)
        let syncedFile = wroteAll && syncFileDescriptor(fd)
        let closedOK = (Darwin.close(fd) == 0)
        guard wroteAll, syncedFile, closedOK else {
            _ = Darwin.unlink(tmpPath)
            return false
        }
        guard Darwin.rename(tmpPath, markerURL.path) == 0 else {
            _ = Darwin.unlink(tmpPath)
            return false
        }
        return syncDirectory(directory.path)
    }

    @discardableResult
    func writeMarkerSync() -> Bool {
        markEnabled()
    }

    /// Removes `sleep-disabled.flag` and fsyncs its parent directory once `SleepDisabled == 0` is verified.
    func removeMarkerSync() {
        _ = Darwin.unlink(markerURL.path)
        _ = syncDirectory(directory.path)
    }

    private func writeAllBytes(_ bytes: [UInt8], to fd: Int32) -> Bool {
        bytes.withUnsafeBytes { raw in
            guard var base = raw.baseAddress else { return false }
            var remaining = raw.count
            while remaining > 0 {
                let written = Darwin.write(fd, base, remaining)
                if written > 0 {
                    base = base.advanced(by: written)
                    remaining -= written
                } else if written < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }

    private func syncFileDescriptor(_ fd: Int32) -> Bool {
        if Darwin.fcntl(fd, F_FULLFSYNC) == 0 {
            return true
        }
        return Darwin.fsync(fd) == 0
    }

    private func syncDirectory(_ path: String) -> Bool {
        let dirFD = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard dirFD >= 0 else { return false }
        let synced = syncFileDescriptor(dirFD)
        Darwin.close(dirFD)
        return synced
    }
}

/// Cross-process `flock(LOCK_EX)` and `posix_spawn` execution primitives shared by Crisper's
/// main app, `crisperctl --pmset-exec`, and `crisperctl --crash-guard` (R3-1 / R3-3).
enum PowerGuardLock {
    /// Acquires an exclusive advisory `flock(LOCK_EX | LOCK_NB)` on `path` with bounded polling.
    /// Returns an `O_CLOEXEC` file descriptor on success, or `-1` on abort/timeout/error.
    static func acquire(
        path: String,
        timeout: TimeInterval,
        shouldAbort: () -> Bool = { false }
    ) -> Int32 {
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent()
        try? FileManager.default.createDirectory(
            at: parent,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let fd = Darwin.open(path, O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { return -1 }

        let deadline = Date().addingTimeInterval(max(0.05, timeout))
        while true {
            if shouldAbort() {
                Darwin.close(fd)
                return -1
            }
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                return fd
            }
            if errno != EWOULDBLOCK && errno != EINTR {
                Darwin.close(fd)
                return -1
            }
            if Date() >= deadline {
                Darwin.close(fd)
                return -1
            }
            usleep(10_000)
        }
    }

    static func release(_ fd: Int32) {
        guard fd >= 0 else { return }
        _ = flock(fd, LOCK_UN)
        Darwin.close(fd)
    }

    /// Non-blocking EOF check on a pipe read descriptor (used by `--pmset-exec --abort-on-stdin-eof`
    /// so an orphaned ON child aborts if its parent app died before lock acquisition).
    static func isPipeClosed(_ fd: Int32) -> Bool {
        guard fd >= 0 else { return true }
        var pfd = pollfd(fd: fd, events: Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL), revents: 0)
        let rc = Darwin.poll(&pfd, 1, 0)
        if rc < 0 { return errno != EINTR }
        if rc == 0 { return false }
        if (pfd.revents & Int16(POLLHUP | POLLERR | POLLNVAL)) != 0 { return true }
        guard (pfd.revents & Int16(POLLIN)) != 0 else { return false }
        return probeNonBlockingEOF(fd)
    }

    private static func probeNonBlockingEOF(_ fd: Int32) -> Bool {
        let savedFlags = fcntl(fd, F_GETFL)
        let restoreBlocking = savedFlags >= 0 && (savedFlags & O_NONBLOCK) == 0
        if restoreBlocking { _ = fcntl(fd, F_SETFL, savedFlags | O_NONBLOCK) }
        defer {
            if restoreBlocking { _ = fcntl(fd, F_SETFL, savedFlags) }
        }
        var byte: UInt8 = 0
        let count = Darwin.read(fd, &byte, 1)
        if count == 0 { return true }
        return count < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR
    }
}

/// Strict allowlist & parser shared between `crisperctl` and unit tests.
enum PowerGuardCommands {
    static func isAllowedPmsetExecArguments(_ arguments: [String]) -> Bool {
        arguments == ["-a", "disablesleep", "0"] || arguments == ["-a", "disablesleep", "1"]
    }

    static func parseSleepDisabled(_ output: String) -> Bool? {
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("SleepDisabled") else { continue }
            let parts = trimmed.split(whereSeparator: \.isWhitespace)
            guard parts.count >= 2, parts[0] == "SleepDisabled" else { continue }
            if parts[1] == "1" { return true }
            if parts[1] == "0" { return false }
        }
        return nil
    }
}

/// Runs a child process via `posix_spawn` + bounded `waitpid` (NEVER `execv`) so the calling
/// helper process keeps its `O_CLOEXEC` `flock(LOCK_EX)` held until the child fully exits (R3-1).
enum PowerGuardProcess {
    struct SpawnResult: Equatable, Sendable {
        let exitCode: Int32
        let stdout: Data
        let timedOut: Bool
        let spawnError: Int32
    }

    static func spawnAndWait(
        executablePath: String,
        arguments: [String],
        timeout: TimeInterval,
        captureStdout: Bool = false,
        inheritStderr: Bool = true,
        waitWithoutSignalingOnTimeout: Bool = false
    ) -> SpawnResult {
        var stdoutPipe: [Int32] = [-1, -1]
        if captureStdout && !openCapturePipe(&stdoutPipe) {
            return SpawnResult(exitCode: -1, stdout: Data(), timedOut: false, spawnError: errno)
        }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        configureFileActions(&actions, stdoutPipe: stdoutPipe, captureStdout: captureStdout, inheritStderr: inheritStderr)

        let (pid, spawnRC) = spawnChild(executablePath: executablePath, arguments: arguments, actions: &actions)
        if stdoutPipe[1] >= 0 { Darwin.close(stdoutPipe[1]) }
        guard spawnRC == 0 else {
            if stdoutPipe[0] >= 0 { Darwin.close(stdoutPipe[0]) }
            return SpawnResult(exitCode: -1, stdout: Data(), timedOut: false, spawnError: spawnRC)
        }
        defer { if stdoutPipe[0] >= 0 { Darwin.close(stdoutPipe[0]) } }

        if waitWithoutSignalingOnTimeout {
            return waitUntilNaturalExit(pid: pid, stdoutReadFD: stdoutPipe[0])
        }
        return waitForChild(pid: pid, stdoutReadFD: stdoutPipe[0], timeout: timeout)
    }

    /// R6-1 / R7-1: Waits patiently for a supervising child (e.g., `sudo -n pmset -a disablesleep 1/0`)
    /// to exit naturally without sending `SIGTERM`/`SIGKILL`, retrying `waitpid` across `EINTR`
    /// so root `pmset` finishes completely before `pmset -g` readback and `flock(LOCK_EX)` release.
    private static func waitUntilNaturalExit(
        pid: pid_t,
        stdoutReadFD: Int32
    ) -> SpawnResult {
        var captured = Data()
        var status: Int32 = 0
        while true {
            drainNonBlocking(fd: stdoutReadFD, into: &captured)
            if stdoutReadFD >= 0 {
                let waited = waitpid(pid, &status, WNOHANG)
                if waited == pid || (waited < 0 && errno != EINTR) { break }
                usleep(10_000)
            } else {
                let waited = waitpid(pid, &status, 0)
                if waited == pid || (waited < 0 && errno != EINTR) { break }
            }
        }
        drainNonBlocking(fd: stdoutReadFD, into: &captured)
        return SpawnResult(exitCode: decodeExitCode(status), stdout: captured, timedOut: false, spawnError: 0)
    }

    private static func openCapturePipe(_ pair: inout [Int32]) -> Bool {
        guard Darwin.pipe(&pair) == 0 else { return false }
        let fdFlags = fcntl(pair[0], F_GETFD)
        if fdFlags >= 0 { _ = fcntl(pair[0], F_SETFD, fdFlags | FD_CLOEXEC) }
        let statusFlags = fcntl(pair[0], F_GETFL)
        if statusFlags >= 0 { _ = fcntl(pair[0], F_SETFL, statusFlags | O_NONBLOCK) }
        return true
    }

    private static func configureFileActions(
        _ actions: inout posix_spawn_file_actions_t?,
        stdoutPipe: [Int32],
        captureStdout: Bool,
        inheritStderr: Bool
    ) {
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        if captureStdout {
            posix_spawn_file_actions_adddup2(&actions, stdoutPipe[1], STDOUT_FILENO)
            posix_spawn_file_actions_addclose(&actions, stdoutPipe[0])
            posix_spawn_file_actions_addclose(&actions, stdoutPipe[1])
        } else {
            posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
        }
        if !inheritStderr {
            posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
        }
    }

    private static func spawnChild(
        executablePath: String,
        arguments: [String],
        actions: inout posix_spawn_file_actions_t?
    ) -> (pid_t, Int32) {
        let argvStrings = [executablePath] + arguments
        var cArgs: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) }
        cArgs.append(nil)
        defer { for ptr in cArgs { free(ptr) } }

        let envStrings = ["PATH=/usr/bin:/bin:/usr/sbin:/sbin"]
        var cEnv: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) }
        cEnv.append(nil)
        defer { for ptr in cEnv { free(ptr) } }

        var attrs: posix_spawnattr_t?
        posix_spawnattr_init(&attrs)
        defer { posix_spawnattr_destroy(&attrs) }
        // R5-2: Place spawned child in its own process group (`pgid == pid`) so timeout cleanup
        // can signal the entire group `-pid` and never race stray descendants.
        posix_spawnattr_setflags(&attrs, Int16(POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&attrs, 0)

        var pid: pid_t = 0
        let rc = posix_spawn(&pid, executablePath, &actions, &attrs, &cArgs, &cEnv)
        return (pid, rc)
    }

    private static func waitForChild(
        pid: pid_t,
        stdoutReadFD: Int32,
        timeout: TimeInterval
    ) -> SpawnResult {
        var captured = Data()
        let deadline = Date().addingTimeInterval(max(0.05, timeout))
        var status: Int32 = 0
        var exited = false
        var timedOut = false

        while true {
            drainNonBlocking(fd: stdoutReadFD, into: &captured)
            let waited = waitpid(pid, &status, WNOHANG)
            if waited == pid || (waited < 0 && errno != EINTR) {
                exited = true
                break
            }
            if Date() >= deadline {
                timedOut = true
                break
            }
            usleep(10_000)
        }

        if !exited {
            terminateAndReap(pid: pid, stdoutReadFD: stdoutReadFD, status: &status, captured: &captured)
        }
        drainNonBlocking(fd: stdoutReadFD, into: &captured)
        return SpawnResult(exitCode: decodeExitCode(status), stdout: captured, timedOut: timedOut, spawnError: 0)
    }

    /// R5-2: Signals the child's entire process group `-pid` and retries `waitpid` across `EINTR`
    /// so `SIGTERM` delivered to `crisperctl --pmset-exec` can NEVER make `waitpid` return early
    /// while the inner `sudo` child is still alive and writing `pmset`.
    private static func terminateAndReap(
        pid: pid_t,
        stdoutReadFD: Int32,
        status: inout Int32,
        captured: inout Data
    ) {
        _ = Darwin.kill(-pid, SIGTERM)
        let killDeadline = Date().addingTimeInterval(0.2)
        while Date() < killDeadline {
            drainNonBlocking(fd: stdoutReadFD, into: &captured)
            let waited = waitpid(pid, &status, WNOHANG)
            if waited == pid || (waited < 0 && errno != EINTR) { return }
            usleep(10_000)
        }
        _ = Darwin.kill(-pid, SIGKILL)
        while true {
            drainNonBlocking(fd: stdoutReadFD, into: &captured)
            let waited = waitpid(pid, &status, 0)
            if waited == pid || (waited < 0 && errno != EINTR) {
                return
            }
        }
    }

    private static func drainNonBlocking(fd: Int32, into data: inout Data) {
        guard fd >= 0 else { return }
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = Darwin.read(fd, &buf, buf.count)
            if count > 0 {
                data.append(contentsOf: buf.prefix(count))
            } else {
                break
            }
        }
    }

    private static func decodeExitCode(_ status: Int32) -> Int32 {
        let sig = status & 0x7F
        return sig == 0 ? ((status >> 8) & 0xFF) : (128 + sig)
    }
}

/// Lock-serialized executor backing `crisperctl --pmset-exec` (R3-1).
/// Holds `flock(LOCK_EX)` in the helper child process across BOTH the `pmset` write AND the
/// post-write `pmset -g` readback so parent `SIGKILL` never drops the lock early.
enum PmsetExecEngine {
    struct Config: Sendable {
        let lockPath: String
        let arguments: [String]
        let lockTimeout: TimeInterval
        let commandTimeout: TimeInterval
        let abortOnStdinEOF: Bool

        init(
            lockPath: String,
            arguments: [String],
            lockTimeout: TimeInterval = 3.0,
            commandTimeout: TimeInterval = 8.0,
            abortOnStdinEOF: Bool = false
        ) {
            self.lockPath = lockPath
            self.arguments = arguments
            self.lockTimeout = lockTimeout
            self.commandTimeout = commandTimeout
            self.abortOnStdinEOF = abortOnStdinEOF
        }
    }

    struct Outcome: Equatable, Sendable {
        let exitCode: Int32
        let readbackStdout: Data
        let abortedBeforeSpawn: Bool
        let lockTimedOut: Bool
        let compensatedOffConfirmed: Bool

        init(
            exitCode: Int32,
            readbackStdout: Data,
            abortedBeforeSpawn: Bool,
            lockTimedOut: Bool,
            compensatedOffConfirmed: Bool = false
        ) {
            self.exitCode = exitCode
            self.readbackStdout = readbackStdout
            self.abortedBeforeSpawn = abortedBeforeSpawn
            self.lockTimedOut = lockTimedOut
            self.compensatedOffConfirmed = compensatedOffConfirmed
        }
    }

    static func run(
        config: Config,
        isCancelled: () -> Bool = { false },
        isStdinEOF: () -> Bool = { false },
        runCommand: (_ arguments: [String], _ timeout: TimeInterval) -> Int32,
        readPmsetOutput: (_ timeout: TimeInterval) -> Data?
    ) -> Outcome {
        guard PowerGuardCommands.isAllowedPmsetExecArguments(config.arguments) else {
            return Outcome(exitCode: 64, readbackStdout: Data(), abortedBeforeSpawn: true, lockTimedOut: false)
        }

        func shouldAbort() -> Bool {
            isCancelled() || (config.abortOnStdinEOF && isStdinEOF())
        }
        let lockFD = PowerGuardLock.acquire(
            path: config.lockPath,
            timeout: config.lockTimeout,
            shouldAbort: shouldAbort
        )
        guard lockFD >= 0 else {
            let aborted = shouldAbort()
            return Outcome(
                exitCode: aborted ? 130 : 75,
                readbackStdout: Data(),
                abortedBeforeSpawn: aborted,
                lockTimedOut: !aborted
            )
        }
        defer { PowerGuardLock.release(lockFD) }

        // R4-2: Re-check abort right after acquiring flock and before posix_spawn.
        if shouldAbort() {
            return Outcome(exitCode: 130, readbackStdout: Data(), abortedBeforeSpawn: true, lockTimedOut: false)
        }

        let code = runCommand(config.arguments, config.commandTimeout)
        let readbackTimeout = min(1.5, max(0.2, config.commandTimeout))
        let isSleepDisableOn = (config.arguments == ["-a", "disablesleep", "1"])

        func runCompensatingOffInLock() -> Outcome {
            _ = runCommand(["-a", "disablesleep", "0"], config.commandTimeout)
            let compReadback = readPmsetOutput(readbackTimeout) ?? Data()
            let parsed = String(data: compReadback, encoding: .utf8)
                .flatMap(PowerGuardCommands.parseSleepDisabled)
            return Outcome(
                exitCode: 130,
                readbackStdout: compReadback,
                abortedBeforeSpawn: false,
                lockTimedOut: false,
                compensatedOffConfirmed: parsed == false
            )
        }

        // R4-2: If ON (`disablesleep 1`) was cancelled via SIGTERM/EOF AFTER spawn, wait until ON
        // finished (above) and immediately execute compensating OFF + readback INSIDE THE SAME LOCK.
        if isSleepDisableOn && shouldAbort() {
            return runCompensatingOffInLock()
        }

        let readback = code == 0 ? (readPmsetOutput(readbackTimeout) ?? Data()) : Data()

        // R5-3: Re-check cancel AFTER ON readback and BEFORE releasing flock(LOCK_EX) so a late
        // SIGTERM/EOF arriving during `pmset -g` still triggers in-lock compensating OFF.
        if isSleepDisableOn && shouldAbort() {
            return runCompensatingOffInLock()
        }

        return Outcome(exitCode: code, readbackStdout: readback, abortedBeforeSpawn: false, lockTimedOut: false)
    }
}

/// EOF crash-recovery coordinator backing `crisperctl --crash-guard` (R3-1 / R3-3).
/// Retries acquiring the shared `flock(LOCK_EX)` across bounded windows and NEVER blindly writes
/// `pmset disablesleep 0` without holding the lock; holds the lock through Selector 12 clear,
/// `pmset` OFF via `posix_spawn` + `waitpid`, and `pmset -g` confirmation.
enum CrashGuardRecoveryEngine {
    struct Config: Sendable {
        let lockPath: String
        let resetPmset: Bool
        let lockAttempts: Int
        let lockWindowSeconds: TimeInterval
        let retryPauseMicroseconds: useconds_t

        init(
            lockPath: String,
            resetPmset: Bool,
            lockAttempts: Int = 5,
            lockWindowSeconds: TimeInterval = 3.0,
            retryPauseMicroseconds: useconds_t = 50_000
        ) {
            self.lockPath = lockPath
            self.resetPmset = resetPmset
            self.lockAttempts = max(1, lockAttempts)
            self.lockWindowSeconds = lockWindowSeconds
            self.retryPauseMicroseconds = retryPauseMicroseconds
        }
    }

    struct RecoveryResult: Equatable, Sendable {
        let lockAcquired: Bool
        let selector12Cleared: Bool
        let pmsetResetConfirmed: Bool
    }

    static func runEOFRecovery(
        config: Config,
        clearSelector12: () -> Bool,
        runPmsetOff: () -> Int32,
        readSleepDisabled: () -> Bool?
    ) -> RecoveryResult {
        var lockFD: Int32 = -1
        for attempt in 0..<config.lockAttempts {
            lockFD = PowerGuardLock.acquire(path: config.lockPath, timeout: config.lockWindowSeconds)
            if lockFD >= 0 { break }
            if attempt + 1 < config.lockAttempts && config.retryPauseMicroseconds > 0 {
                usleep(config.retryPauseMicroseconds)
            }
        }

        guard lockFD >= 0 else {
            // R3-1: NEVER race an active lock holder with an unlocked pmset OFF write.
            let selectorCleared = clearSelector12()
            return RecoveryResult(
                lockAcquired: false,
                selector12Cleared: selectorCleared,
                pmsetResetConfirmed: !config.resetPmset
            )
        }
        defer { PowerGuardLock.release(lockFD) }

        let selectorCleared = clearSelector12()
        guard config.resetPmset else {
            return RecoveryResult(lockAcquired: true, selector12Cleared: selectorCleared, pmsetResetConfirmed: true)
        }

        var confirmed = false
        for attempt in 0..<2 {
            _ = runPmsetOff()
            if readSleepDisabled() == false {
                confirmed = true
                break
            }
            if attempt == 0 && config.retryPauseMicroseconds > 0 {
                usleep(config.retryPauseMicroseconds)
            }
        }
        return RecoveryResult(lockAcquired: true, selector12Cleared: selectorCleared, pmsetResetConfirmed: confirmed)
    }
}
