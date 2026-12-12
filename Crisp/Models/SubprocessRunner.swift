import Darwin
import Foundation
import os

/// Configuration for running an external executable with bounded timeout and parallel pipe draining.
struct SubprocessRequest: Sendable {
    let executablePath: String
    let arguments: [String]
    let stdinData: Data?
    let environment: [String: String]
    let timeout: TimeInterval
    let captureOutput: Bool
    /// Optional cross-process `flock(LOCK_EX)` path held across subprocess execution (R2-1).
    let exclusiveLockPath: String?
    /// Optional cross-process `flock(LOCK_EX)` path waited on BEFORE atomic launch and released
    /// right before spawning a child (such as `crisperctl --pmset-exec`) that acquires the same lock (R3-1/R3-2).
    let preLaunchLockWaitPath: String?
    let exclusiveLockTimeout: TimeInterval
    /// Keeps the parent's stdin write handle open until after child exit (closed on abort/SIGKILL)
    /// so `crisperctl --pmset-exec --abort-on-stdin-eof` can detect parent death before spawning `sudo`.
    let keepStdinOpenUntilExit: Bool
    /// When `false` (used for lock-holding executors like `crisperctl --pmset-exec`), cancellation,
    /// drain, and timeout ONLY close stdin + send `SIGTERM` and NEVER escalate to `SIGKILL` (R4-1).
    let allowForceKill: Bool

    init(
        executablePath: String,
        arguments: [String],
        stdinData: Data? = nil,
        environment: [String: String] = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"],
        timeout: TimeInterval = 5.0,
        captureOutput: Bool = true,
        exclusiveLockPath: String? = nil,
        preLaunchLockWaitPath: String? = nil,
        exclusiveLockTimeout: TimeInterval = 3.0,
        keepStdinOpenUntilExit: Bool = false,
        allowForceKill: Bool = true
    ) {
        self.executablePath = executablePath
        self.arguments = arguments
        self.stdinData = stdinData
        self.environment = environment
        self.timeout = max(0.05, timeout)
        self.captureOutput = captureOutput
        self.exclusiveLockPath = exclusiveLockPath
        self.preLaunchLockWaitPath = preLaunchLockWaitPath
        self.exclusiveLockTimeout = max(0.05, exclusiveLockTimeout)
        self.keepStdinOpenUntilExit = keepStdinOpenUntilExit
        self.allowForceKill = allowForceKill
    }
}

/// Result of executing a subprocess with timeout, cancellation, and parallel stdout/stderr capture.
struct SubprocessOutput: Equatable, Sendable {
    let exitCode: Int32
    let stdout: Data
    let stderr: Data
    let timedOut: Bool
    let cancelled: Bool
    let launchError: String?

    var succeeded: Bool {
        launchError == nil && !timedOut && !cancelled && exitCode == 0
    }

    var stdoutText: String {
        String(data: stdout, encoding: .utf8) ?? ""
    }

    var stderrText: String {
        String(data: stderr, encoding: .utf8) ?? ""
    }
}

private struct RegistrySlot {
    var process: Process?
    var stdinWriteHandle: FileHandle?
    let abortOnShutdown: Bool
    let allowForceKill: Bool
    let expectedOnEpoch: UInt64?
}

private struct RegistryState {
    var isSealed = false
    var onEpoch: UInt64 = 1
    var canStartOn = true
    var nextSlotID: UInt64 = 1
    var slots: [UInt64: RegistrySlot] = [:]
}

/// Thread-safe, sealable registry tracking active subprocesses (such as in-flight `pmset`
/// writes) AND the atomic `onEpoch` / `canStartOn` launch gate under ONE lock (R2-1 / R3-2).
final class InFlightProcessRegistry: @unchecked Sendable {
    enum AtomicLaunchResult {
        case launched
        case aborted
        case launchFailed(Error)
    }

    private let lock = OSAllocatedUnfairLock(initialState: RegistryState())
    private let group = DispatchGroup()

    var isSealed: Bool {
        lock.withLock { $0.isSealed }
    }

    var currentOnEpoch: UInt64 {
        lock.withLock { $0.onEpoch }
    }

    var canStartOn: Bool {
        lock.withLock { !$0.isSealed && $0.canStartOn }
    }

    var activeCount: Int {
        lock.withLock { $0.slots.count }
    }

    /// Updates `canStartOn` without advancing `onEpoch` (used when eligibility is restored).
    func setCanStartOn(_ allowed: Bool) {
        lock.withLock { state in
            state.canStartOn = allowed && !state.isSealed
        }
    }

    /// Atomically bumps `onEpoch` and updates `canStartOn` (e.g. on `WillSleep`, lease release,
    /// or authorization removal) so any queued `ON` launch holding an older epoch is rejected
    /// before `Process.run()` (R3-2). Optionally signals already-running `ON` slots.
    @discardableResult
    func invalidateOnEpoch(canStartOn: Bool = false, terminatePendingOn: Bool = true) -> UInt64 {
        let (epoch, pendingOnSlots) = lock.withLock { state -> (UInt64, [RegistrySlot]) in
            state.onEpoch &+= 1
            state.canStartOn = canStartOn && !state.isSealed
            let matching = terminatePendingOn
                ? state.slots.values.filter { $0.expectedOnEpoch != nil }
                : []
            return (state.onEpoch, matching)
        }
        for entry in pendingOnSlots {
            try? entry.stdinWriteHandle?.close()
            if let proc = entry.process, proc.isRunning {
                proc.terminate()
            }
        }
        return epoch
    }

    /// Captures the current `onEpoch` atomically if and only if `ON` is currently eligible.
    func captureOnEpochIfEligible() -> UInt64? {
        lock.withLock { state in
            guard !state.isSealed && state.canStartOn else { return nil }
            return state.onEpoch
        }
    }

    /// Atomically reserves an execution slot BEFORE `Process.run()`. Returns `nil` once sealed
    /// or if `expectedOnEpoch` is already stale/ineligible.
    func reserveSlot(
        abortOnShutdown: Bool,
        expectedOnEpoch: UInt64? = nil,
        allowForceKill: Bool = true
    ) -> UInt64? {
        lock.withLock { state in
            guard !state.isSealed else { return nil }
            if let expectedOnEpoch {
                guard state.canStartOn && state.onEpoch == expectedOnEpoch else { return nil }
            }
            let id = state.nextSlotID
            state.nextSlotID &+= 1
            state.slots[id] = RegistrySlot(
                process: nil,
                stdinWriteHandle: nil,
                abortOnShutdown: abortOnShutdown,
                allowForceKill: allowForceKill,
                expectedOnEpoch: expectedOnEpoch
            )
            group.enter()
            return id
        }
    }

    /// Re-checks seal & epoch eligibility under the single lock; returns `false` if shutdown
    /// sealed the registry or `WillSleep`/lease-loss invalidated `expectedOnEpoch`.
    func canLaunch(slotID: UInt64, expectedOnEpoch: UInt64? = nil) -> Bool {
        lock.withLock { state in
            guard !state.isSealed, let slot = state.slots[slotID] else { return false }
            if let expected = expectedOnEpoch ?? slot.expectedOnEpoch {
                guard state.canStartOn && state.onEpoch == expected else { return false }
            }
            return true
        }
    }

    /// Atomically validates seal + `expectedOnEpoch` + `canStartOn` AND runs `process.run()` +
    /// attaches the handle inside the SAME single lock (R3-2), eliminating any TOCTOU window
    /// between lock/epoch verification and child spawn.
    func launchAtomically(
        slotID: UInt64,
        expectedOnEpoch: UInt64?,
        process: Process,
        stdinWriteHandle: FileHandle?
    ) -> AtomicLaunchResult {
        lock.withLock { state in
            guard !state.isSealed, var slot = state.slots[slotID] else { return .aborted }
            if let expected = expectedOnEpoch ?? slot.expectedOnEpoch {
                guard state.canStartOn && state.onEpoch == expected else { return .aborted }
            }
            do {
                try process.run()
            } catch {
                return .launchFailed(error)
            }
            slot.process = process
            slot.stdinWriteHandle = stdinWriteHandle
            state.slots[slotID] = slot
            return .launched
        }
    }

    /// Attaches a freshly launched `Process` to its reserved slot. Returns `false` if the registry
    /// was sealed during `Process.run()` and this slot is marked `abortOnShutdown`, signalling the
    /// caller to terminate it immediately.
    @discardableResult
    func attachProcess(_ process: Process, to slotID: UInt64) -> Bool {
        lock.withLock { state in
            guard var slot = state.slots[slotID] else { return false }
            slot.process = process
            state.slots[slotID] = slot
            return !(state.isSealed && slot.abortOnShutdown)
        }
    }

    func releaseSlot(_ slotID: UInt64) {
        let removed = lock.withLock { state in
            state.slots.removeValue(forKey: slotID) != nil
        }
        if removed {
            group.leave()
        }
    }

    /// Reversible pre-termination drain (R4-1 / R4-6): bumps `onEpoch`, blocks new ON launches,
    /// closes stdin + sends `SIGTERM` to active `abortOnShutdown` slots WITHOUT sealing the registry
    /// and WITHOUT `SIGKILL`, returning `true` only if all slots drained within `timeout`.
    @discardableResult
    func drainPendingOnWithoutSealingSync(timeout: TimeInterval) -> Bool {
        let entries = lock.withLock { state -> [RegistrySlot] in
            state.canStartOn = false
            state.onEpoch &+= 1
            return Array(state.slots.values)
        }
        guard !entries.isEmpty else { return true }
        for entry in entries where entry.abortOnShutdown {
            try? entry.stdinWriteHandle?.close()
            if let proc = entry.process, proc.isRunning {
                proc.terminate()
            }
        }
        return group.wait(timeout: .now() + max(0.05, timeout)) == .success
    }

    /// Atomically seals the registry against all future reservations, bumps `onEpoch`, sends
    /// stdin EOF + `SIGTERM` to every active `abortOnShutdown` process, and waits up to `timeout`.
    /// R4-1: NEVER sends `SIGKILL` to slots with `allowForceKill == false` (lock-holding executors).
    /// Returns `true` only when all tracked slots actually finished before returning.
    @discardableResult
    func sealAndDrainOrAbortSync(timeout: TimeInterval) -> Bool {
        let entries = lock.withLock { state -> [RegistrySlot] in
            state.isSealed = true
            state.canStartOn = false
            state.onEpoch &+= 1
            return Array(state.slots.values)
        }
        guard !entries.isEmpty else { return true }

        for entry in entries where entry.abortOnShutdown {
            try? entry.stdinWriteHandle?.close()
            if let proc = entry.process, proc.isRunning {
                proc.terminate()
            }
        }

        let waitResult = group.wait(timeout: .now() + max(0.05, timeout))
        guard waitResult == .timedOut else { return true }

        let lingering = lock.withLock { Array($0.slots.values) }
        var killedAny = false
        for entry in lingering where entry.abortOnShutdown {
            try? entry.stdinWriteHandle?.close()
            guard entry.allowForceKill else { continue }
            if let proc = entry.process, proc.isRunning {
                let pid = proc.processIdentifier
                if pid > 0 {
                    kill(pid, SIGKILL)
                    killedAny = true
                }
            }
        }
        if killedAny {
            return group.wait(timeout: .now() + 0.2) == .success
        }
        return lock.withLock { $0.slots.isEmpty }
    }

    @discardableResult
    func drainOrAbortSync(timeout: TimeInterval) -> Bool {
        sealAndDrainOrAbortSync(timeout: timeout)
    }
}

private struct SubprocessExecutionState {
    var started = false
    var finished = false
    var timedOut = false
    var cancelled = false
    var lateCleanup: (@Sendable () -> Void)?
}

/// Runs subprocesses with concurrent stdout/stderr draining (eliminating dual-pipe buffer deadlocks),
/// bounded wall-clock timeouts (`SIGTERM` -> `SIGKILL`), and cooperative Swift Task cancellation.
enum SubprocessRunner {
    private final class PipeBuffer: @unchecked Sendable {
        var data = Data()
    }

    private final class ExecutionHandle: @unchecked Sendable {
        let process = Process()
        let allowForceKill: Bool
        private let stateLock = OSAllocatedUnfairLock(initialState: SubprocessExecutionState())

        init(allowForceKill: Bool = true) {
            self.allowForceKill = allowForceKill
        }

        func markStarted() -> Bool {
            stateLock.withLock { state in
                state.started = true
                return state.cancelled
            }
        }

        func markFinished() -> (@Sendable () -> Void)? {
            stateLock.withLock { state in
                state.finished = true
                let cleanup = state.lateCleanup
                state.lateCleanup = nil
                return cleanup
            }
        }

        /// R5-1: Atomically hands off late cleanup to `terminationHandler` if the child is still
        /// running. Returns `true` if handed off (caller MUST NOT read `terminationStatus`), or
        /// `false` if the child already finished.
        func handOffCleanupIfStillRunning(_ cleanup: @escaping @Sendable () -> Void) -> Bool {
            stateLock.withLock { state in
                guard !state.finished else { return false }
                state.lateCleanup = cleanup
                return true
            }
        }

        func markTimedOutAndTerminate() {
            let shouldKill = stateLock.withLock { state -> Bool in
                guard !state.finished else { return false }
                state.timedOut = true
                return state.started
            }
            if shouldKill {
                terminateWithEscalation()
            }
        }

        func markCancelledAndTerminate() {
            let shouldKill = stateLock.withLock { state -> Bool in
                guard !state.finished else { return false }
                state.cancelled = true
                return state.started
            }
            if shouldKill {
                terminateWithEscalation()
            }
        }

        func terminateWithEscalation() {
            guard process.isRunning else { return }
            process.terminate()
            guard allowForceKill else { return }
            let deadline = Date().addingTimeInterval(0.2)
            while process.isRunning && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
            if process.isRunning {
                let pid = process.processIdentifier
                if pid > 0 {
                    kill(pid, SIGKILL)
                }
            }
        }

        var flags: (timedOut: Bool, cancelled: Bool) {
            stateLock.withLock { ($0.timedOut, $0.cancelled) }
        }

        var isCancelled: Bool {
            stateLock.withLock { $0.cancelled }
        }
    }

    /// Executes `request` synchronously with bounded timeout and parallel pipe readers.
    static func runSync(
        _ request: SubprocessRequest,
        registry: InFlightProcessRegistry? = nil,
        abortOnShutdown: Bool = false,
        expectedOnEpoch: UInt64? = nil
    ) -> SubprocessOutput {
        let handle = ExecutionHandle(allowForceKill: request.allowForceKill)
        return executeBlocking(
            request,
            handle: handle,
            registry: registry,
            abortOnShutdown: abortOnShutdown,
            expectedOnEpoch: expectedOnEpoch
        )
    }

    /// Executes `request` off the caller's actor with cooperative cancellation, bounded timeout,
    /// and parallel stdout/stderr pipe draining.
    /// When `registry` is provided, reserves the slot synchronously BEFORE scheduling onto the
    /// background queue so a concurrent shutdown seal or epoch bump can never miss a queued launch.
    static func run(
        _ request: SubprocessRequest,
        registry: InFlightProcessRegistry? = nil,
        abortOnShutdown: Bool = false,
        expectedOnEpoch: UInt64? = nil
    ) async -> SubprocessOutput {
        let reservedSlotID: UInt64?
        if let registry {
            guard let slot = registry.reserveSlot(
                abortOnShutdown: abortOnShutdown,
                expectedOnEpoch: expectedOnEpoch,
                allowForceKill: request.allowForceKill
            ) else {
                return cancelledOutput()
            }
            reservedSlotID = slot
        } else {
            reservedSlotID = nil
        }

        let handle = ExecutionHandle(allowForceKill: request.allowForceKill)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .default).async {
                    let output = executeBlocking(
                        request,
                        handle: handle,
                        registry: registry,
                        abortOnShutdown: abortOnShutdown,
                        expectedOnEpoch: expectedOnEpoch,
                        preReservedSlotID: reservedSlotID
                    )
                    continuation.resume(returning: output)
                }
            }
        } onCancel: {
            DispatchQueue.global(qos: .default).async {
                handle.markCancelledAndTerminate()
            }
        }
    }

    private static func cancelledOutput(timedOut: Bool = false) -> SubprocessOutput {
        SubprocessOutput(
            exitCode: -3,
            stdout: Data(),
            stderr: Data(),
            timedOut: timedOut,
            cancelled: !timedOut,
            launchError: nil
        )
    }

    private static func executeBlocking(
        _ request: SubprocessRequest,
        handle: ExecutionHandle,
        registry: InFlightProcessRegistry?,
        abortOnShutdown: Bool,
        expectedOnEpoch: UInt64?,
        preReservedSlotID: UInt64? = nil
    ) -> SubprocessOutput {
        let slotID: UInt64?
        if let registry {
            if let preReservedSlotID {
                slotID = preReservedSlotID
            } else if let fresh = registry.reserveSlot(
                abortOnShutdown: abortOnShutdown,
                expectedOnEpoch: expectedOnEpoch,
                allowForceKill: request.allowForceKill
            ) {
                slotID = fresh
            } else {
                return cancelledOutput()
            }
        } else {
            slotID = nil
        }
        var cleanupHandedOff = false
        defer {
            if !cleanupHandedOff, let registry, let slotID {
                registry.releaseSlot(slotID)
            }
        }

        let shouldAbort: () -> Bool = {
            if handle.isCancelled { return true }
            if let registry, let slotID {
                return !registry.canLaunch(slotID: slotID, expectedOnEpoch: expectedOnEpoch)
            }
            return false
        }

        var lockFD: Int32 = -1
        if let lockPath = request.exclusiveLockPath {
            let acquired = acquireFileLock(
                path: lockPath,
                timeout: request.exclusiveLockTimeout,
                shouldAbort: shouldAbort
            )
            guard acquired >= 0 else {
                return cancelledOutput(timedOut: !shouldAbort())
            }
            lockFD = acquired
        } else if let probePath = request.preLaunchLockWaitPath {
            let probeFD = acquireFileLock(
                path: probePath,
                timeout: request.exclusiveLockTimeout,
                shouldAbort: shouldAbort
            )
            guard probeFD >= 0 else {
                return cancelledOutput(timedOut: !shouldAbort())
            }
            PowerGuardLock.release(probeFD)
        }
        defer {
            if !cleanupHandedOff {
                PowerGuardLock.release(lockFD)
            }
        }

        if shouldAbort() {
            return cancelledOutput()
        }

        return spawnAndCollect(
            request: request,
            handle: handle,
            registry: registry,
            slotID: slotID,
            expectedOnEpoch: expectedOnEpoch,
            lockFD: lockFD,
            cleanupHandedOff: &cleanupHandedOff
        )
    }

    private static func spawnAndCollect(
        request: SubprocessRequest,
        handle: ExecutionHandle,
        registry: InFlightProcessRegistry?,
        slotID: UInt64?,
        expectedOnEpoch: UInt64?,
        lockFD: Int32,
        cleanupHandedOff: inout Bool
    ) -> SubprocessOutput {
        let process = handle.process
        process.executableURL = URL(fileURLWithPath: request.executablePath)
        process.arguments = request.arguments
        process.environment = request.environment

        let needsStdinPipe = (request.stdinData != nil) || request.keepStdinOpenUntilExit
        let stdinPipe = needsStdinPipe ? Pipe() : nil
        if let stdinPipe, request.keepStdinOpenUntilExit {
            let wfd = stdinPipe.fileHandleForWriting.fileDescriptor
            let flags = fcntl(wfd, F_GETFD)
            if flags >= 0 { _ = fcntl(wfd, F_SETFD, flags | FD_CLOEXEC) }
        }
        let stdoutPipe = request.captureOutput ? Pipe() : nil
        let stderrPipe = request.captureOutput ? Pipe() : nil

        process.standardInput = stdinPipe?.fileHandleForReading ?? FileHandle.nullDevice
        process.standardOutput = stdoutPipe ?? FileHandle.nullDevice
        process.standardError = stderrPipe ?? FileHandle.nullDevice

        let exitSemaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            let lateCleanup = handle.markFinished()
            exitSemaphore.signal()
            lateCleanup?()
        }

        let keepOpenHandle = request.keepStdinOpenUntilExit ? stdinPipe?.fileHandleForWriting : nil
        let launchError = startProcess(
            process: process,
            registry: registry,
            slotID: slotID,
            expectedOnEpoch: expectedOnEpoch,
            keepOpenHandle: keepOpenHandle
        )
        if let launchError {
            process.terminationHandler = nil
            closePipeHandles(stdinPipe: stdinPipe, stdoutPipe: stdoutPipe, stderrPipe: stderrPipe)
            return launchError
        }

        if let stdinPipe { try? stdinPipe.fileHandleForReading.close() }
        defer { if request.keepStdinOpenUntilExit { try? keepOpenHandle?.close() } }

        if handle.markStarted() {
            try? keepOpenHandle?.close()
            handle.markCancelledAndTerminate()
        }

        let pipeGroup = DispatchGroup()
        let stdoutBuffer = PipeBuffer()
        let stderrBuffer = PipeBuffer()
        startPipeDrains(
            request: request,
            pipeGroup: pipeGroup,
            stdinPipe: stdinPipe,
            stdoutPipe: stdoutPipe,
            stderrPipe: stderrPipe,
            stdoutBuffer: stdoutBuffer,
            stderrBuffer: stderrBuffer
        )

        if exitSemaphore.wait(timeout: .now() + request.timeout) == .timedOut {
            try? keepOpenHandle?.close()
            handle.markTimedOutAndTerminate()
            _ = exitSemaphore.wait(timeout: .now() + 0.5)
        }

        // R5-1: When `allowForceKill == false` and the child is still running after timeout + grace,
        // NEVER access `process.terminationStatus` (Foundation throws NSInvalidArgumentException).
        // Hand off registry slot & lock cleanup to `terminationHandler` and return timed-out immediately.
        if !request.allowForceKill {
            let handedOff = handle.handOffCleanupIfStillRunning {
                PowerGuardLock.release(lockFD)
                if let registry, let slotID {
                    registry.releaseSlot(slotID)
                }
            }
            if handedOff {
                cleanupHandedOff = true
                let flags = handle.flags
                return SubprocessOutput(
                    exitCode: -2,
                    stdout: Data(),
                    stderr: Data(),
                    timedOut: true,
                    cancelled: flags.cancelled,
                    launchError: nil
                )
            }
        }

        process.waitUntilExit()
        _ = pipeGroup.wait(timeout: .now() + 0.5)
        let flags = handle.flags
        return SubprocessOutput(
            exitCode: process.terminationStatus,
            stdout: stdoutBuffer.data,
            stderr: stderrBuffer.data,
            timedOut: flags.timedOut,
            cancelled: flags.cancelled,
            launchError: nil
        )
    }

    private static func startProcess(
        process: Process,
        registry: InFlightProcessRegistry?,
        slotID: UInt64?,
        expectedOnEpoch: UInt64?,
        keepOpenHandle: FileHandle?
    ) -> SubprocessOutput? {
        if let registry, let slotID {
            switch registry.launchAtomically(
                slotID: slotID,
                expectedOnEpoch: expectedOnEpoch,
                process: process,
                stdinWriteHandle: keepOpenHandle
            ) {
            case .launched:
                return nil
            case .aborted:
                return cancelledOutput()
            case let .launchFailed(error):
                return SubprocessOutput(
                    exitCode: -1, stdout: Data(), stderr: Data(),
                    timedOut: false, cancelled: false, launchError: error.localizedDescription
                )
            }
        }
        do {
            try process.run()
            return nil
        } catch {
            return SubprocessOutput(
                exitCode: -1, stdout: Data(), stderr: Data(),
                timedOut: false, cancelled: false, launchError: error.localizedDescription
            )
        }
    }

    private static func startPipeDrains(
        request: SubprocessRequest,
        pipeGroup: DispatchGroup,
        stdinPipe: Pipe?,
        stdoutPipe: Pipe?,
        stderrPipe: Pipe?,
        stdoutBuffer: PipeBuffer,
        stderrBuffer: PipeBuffer
    ) {
        if let stdinPipe, let stdinData = request.stdinData {
            let closeAfterWrite = !request.keepStdinOpenUntilExit
            pipeGroup.enter()
            DispatchQueue.global(qos: .default).async {
                defer {
                    if closeAfterWrite { try? stdinPipe.fileHandleForWriting.close() }
                    pipeGroup.leave()
                }
                writeAllIgnoringSigpipe(stdinData, to: stdinPipe.fileHandleForWriting.fileDescriptor)
            }
        }
        if let stdoutPipe {
            pipeGroup.enter()
            DispatchQueue.global(qos: .default).async {
                stdoutBuffer.data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                try? stdoutPipe.fileHandleForReading.close()
                pipeGroup.leave()
            }
        }
        if let stderrPipe {
            pipeGroup.enter()
            DispatchQueue.global(qos: .default).async {
                stderrBuffer.data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                try? stderrPipe.fileHandleForReading.close()
                pipeGroup.leave()
            }
        }
    }

    /// Acquires an exclusive advisory `flock(LOCK_EX | LOCK_NB)` on `path` with bounded polling.
    /// Returns the open `O_CLOEXEC` file descriptor on success, or `-1` on timeout/abort/error.
    static func acquireFileLock(
        path: String,
        timeout: TimeInterval,
        shouldAbort: () -> Bool = { false }
    ) -> Int32 {
        PowerGuardLock.acquire(path: path, timeout: timeout, shouldAbort: shouldAbort)
    }

    private static func closePipeHandles(stdinPipe: Pipe?, stdoutPipe: Pipe?, stderrPipe: Pipe?) {
        try? stdinPipe?.fileHandleForReading.close()
        try? stdinPipe?.fileHandleForWriting.close()
        try? stdoutPipe?.fileHandleForReading.close()
        try? stdoutPipe?.fileHandleForWriting.close()
        try? stderrPipe?.fileHandleForReading.close()
        try? stderrPipe?.fileHandleForWriting.close()
    }

    private static func writeAllIgnoringSigpipe(_ data: Data, to fd: Int32) {
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)
        data.withUnsafeBytes { raw in
            guard var base = raw.baseAddress else { return }
            var remaining = raw.count
            while remaining > 0 {
                let written = Darwin.write(fd, base, remaining)
                if written > 0 {
                    base = base.advanced(by: written)
                    remaining -= written
                } else if written < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }
    }
}
