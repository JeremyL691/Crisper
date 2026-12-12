import Darwin
import Foundation

/// Single-source logical-OR lease arbiter between Keep Awake and Smart Dummy so neither
/// subsystem can accidentally drop `pmset -a disablesleep 1` or Selector 12 while the other
/// still requires closed-display operation (e.g. toggling Smart Dummy or hot-plugging Fake HDMI).
struct ClamshellLeaseArbiter: Equatable, Sendable {
    var keepAwakeClamshellLease: Bool = false
    var smartDummyClamshellLease: Bool = false

    /// Effective closed-display sleep-disable state aggregated across all lease holders.
    var effectiveDisableSleep: Bool {
        keepAwakeClamshellLease || smartDummyClamshellLease
    }

    /// True at startup when no lease wants sleep disabled, Crisper previously set `disablesleep 1`
    /// (`managedFlag == true`), and the system still reports `SleepDisabled == 1` (or unreadable).
    func shouldRunStartupOrphanCleanup(
        managedSleepDisabledFlag: Bool,
        systemSleepDisabled: Bool?
    ) -> Bool {
        guard !effectiveDisableSleep, managedSleepDisabledFlag else { return false }
        return systemSleepDisabled != false
    }
}

/// Outcome of a single external-drift verification pass against live `pmset -g`.
enum ClamshellDriftCheckOutcome: Equatable, Sendable {
    case skippedInactiveLease
    case skippedBusy
    case skippedAwaitingAuthorization
    case skippedSystemSleeping
    case unreadable
    case inSync
    case healedDrift
    case healAttemptedFailed
}

/// Low-overhead periodic and wake-triggered external drift monitor for `pmset disablesleep`.
///
/// Schedules a timer ONLY while `effectiveDisableSleep` is true (60s interval, 10s tolerance by
/// default) and invalidates it immediately upon lease release, system sleep, or `stop()`.
@MainActor
final class ClamshellSleepDriftMonitor {
    static let defaultIntervalSeconds: TimeInterval = 60.0
    static let defaultToleranceSeconds: TimeInterval = 10.0
    static let defaultDebounceSeconds: TimeInterval = 2.0

    struct Dependencies {
        var isLeaseActive: () -> Bool
        var isReconcileRunning: () -> Bool
        var isAwaitingAuthorization: () -> Bool
        var isSystemSleeping: () -> Bool = { false }
        var readSystemSleepDisabled: () async -> Bool?
        var ensureCrashGuardArmed: () -> Void
        var healDetectedDrift: () async -> Bool
    }

    private let intervalSeconds: TimeInterval
    private let toleranceSeconds: TimeInterval
    private let debounceSeconds: TimeInterval
    private let nowProvider: () -> CFAbsoluteTime
    private let dependencies: Dependencies

    private var timer: Timer?
    private var activeCheckTask: Task<ClamshellDriftCheckOutcome, Never>?
    private var lastEventCheckTimestamp: CFAbsoluteTime = -.infinity

    var isTimerScheduled: Bool { timer != nil }
    var isCheckInFlight: Bool { activeCheckTask != nil }

    init(
        intervalSeconds: TimeInterval = ClamshellSleepDriftMonitor.defaultIntervalSeconds,
        toleranceSeconds: TimeInterval = ClamshellSleepDriftMonitor.defaultToleranceSeconds,
        debounceSeconds: TimeInterval = ClamshellSleepDriftMonitor.defaultDebounceSeconds,
        nowProvider: @escaping () -> CFAbsoluteTime = { CFAbsoluteTimeGetCurrent() },
        dependencies: Dependencies
    ) {
        self.intervalSeconds = intervalSeconds
        self.toleranceSeconds = toleranceSeconds
        self.debounceSeconds = debounceSeconds
        self.nowProvider = nowProvider
        self.dependencies = dependencies
    }

    /// Synchronizes timer lifecycle strictly with `effectiveDisableSleep` and sleep state.
    func syncTimer(leaseActive: Bool) {
        if leaseActive && !dependencies.isSystemSleeping() {
            startTimerIfNeeded()
        } else {
            stop()
        }
    }

    /// Invalidates the periodic timer and cancels any in-flight verification pass.
    func stop() {
        timer?.invalidate()
        timer = nil
        activeCheckTask?.cancel()
        activeCheckTask = nil
    }

    /// Schedules a debounced, non-reentrant drift verification pass for wake/power-wake callbacks.
    @discardableResult
    func scheduleEventCheck() -> Bool {
        guard dependencies.isLeaseActive(), !dependencies.isSystemSleeping() else {
            stop()
            return false
        }
        guard activeCheckTask == nil else { return false }
        let now = nowProvider()
        guard (now - lastEventCheckTimestamp) >= debounceSeconds else { return false }
        lastEventCheckTimestamp = now
        activeCheckTask = Task { @MainActor [weak self] in
            guard let self else { return .skippedInactiveLease }
            return await self.performCheckCore()
        }
        return true
    }

    /// Runs a single non-reentrant drift verification pass and returns its outcome.
    @discardableResult
    func runCheckNow() async -> ClamshellDriftCheckOutcome {
        if let existing = activeCheckTask {
            return await existing.value
        }
        let task = Task<ClamshellDriftCheckOutcome, Never> { @MainActor [weak self] in
            guard let self else { return .skippedInactiveLease }
            return await self.performCheckCore()
        }
        activeCheckTask = task
        return await task.value
    }

    private func startTimerIfNeeded() {
        guard timer == nil else { return }
        let newTimer = Timer(timeInterval: intervalSeconds, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                _ = await self.runCheckNow()
            }
        }
        newTimer.tolerance = toleranceSeconds
        RunLoop.main.add(newTimer, forMode: .common)
        timer = newTimer
    }

    private func performCheckCore() async -> ClamshellDriftCheckOutcome {
        defer { activeCheckTask = nil }

        guard dependencies.isLeaseActive() else {
            stopTimerOnly()
            return .skippedInactiveLease
        }
        guard !dependencies.isSystemSleeping() else {
            stopTimerOnly()
            return .skippedSystemSleeping
        }
        guard !dependencies.isReconcileRunning() else {
            return .skippedBusy
        }
        guard !dependencies.isAwaitingAuthorization() else {
            return .skippedAwaitingAuthorization
        }

        let liveDisabled = await dependencies.readSystemSleepDisabled()
        guard !Task.isCancelled else { return .skippedInactiveLease }

        guard dependencies.isLeaseActive() else {
            stopTimerOnly()
            return .skippedInactiveLease
        }
        guard !dependencies.isSystemSleeping() else {
            stopTimerOnly()
            return .skippedSystemSleeping
        }
        guard !dependencies.isReconcileRunning() else {
            return .skippedBusy
        }

        switch liveDisabled {
        case .some(true):
            dependencies.ensureCrashGuardArmed()
            return .inSync
        case .some(false):
            let healed = await dependencies.healDetectedDrift()
            return healed ? .healedDrift : .healAttemptedFailed
        case .none:
            return .unreadable
        }
    }

    private func stopTimerOnly() {
        timer?.invalidate()
        timer = nil
    }
}

/// Zero-CPU, zero-polling, PID-reuse-proof Pipe-EOF crash guard child process.
///
/// While armed, the parent holds the write end of an anonymous pipe open and the child blocks
/// inside kernel `read(0, ...)`. If the parent crashes or receives `SIGKILL`, the kernel closes
/// the write end immediately, delivering EOF to the child which clears IOPMrootDomain Selector 12
/// and (when armed with `.selector12AndPmset`) runs `/usr/bin/sudo -n /usr/bin/pmset -a disablesleep 0`.
///
/// On normal disarm, the parent sends `SIGTERM` first, closes the write end, and reaps the child
/// synchronously. If shutdown cannot verify `SleepDisabled == 0`, `preserveArmedForProcessExit()`
/// intentionally leaves the guard running so process exit delivers EOF and triggers fallback recovery.
final class SleepDisableCrashGuard {
    enum Scope: Equatable, Sendable {
        case selector12Only
        case selector12AndPmset
    }

    private let commandProvider: (Scope) -> (executablePath: String, arguments: [String])?
    let canResetSelector12: Bool
    let requiresReadyHandshake: Bool
    private let readyTimeoutSeconds: TimeInterval

    private var process: Process?
    private var pipe: Pipe?
    private(set) var armedScope: Scope?
    private(set) var isPreservedForExit: Bool = false

    init(
        executablePath: String = "/bin/sh",
        arguments: [String] = ["-c", PrivilegedHelperCommand.crashGuardShellScript],
        canResetSelector12: Bool = false,
        requiresReadyHandshake: Bool = false,
        readyTimeoutSeconds: TimeInterval = 1.0
    ) {
        self.canResetSelector12 = canResetSelector12
        self.requiresReadyHandshake = requiresReadyHandshake
        self.readyTimeoutSeconds = max(0.05, readyTimeoutSeconds)
        self.commandProvider = { _ in (executablePath, arguments) }
    }

    init(
        canResetSelector12: Bool,
        requiresReadyHandshake: Bool = false,
        readyTimeoutSeconds: TimeInterval = 1.0,
        commandProvider: @escaping (Scope) -> (executablePath: String, arguments: [String])?
    ) {
        self.canResetSelector12 = canResetSelector12
        self.requiresReadyHandshake = requiresReadyHandshake
        self.readyTimeoutSeconds = max(0.05, readyTimeoutSeconds)
        self.commandProvider = commandProvider
    }

    /// Creates the production crash guard backed strictly by bundled `crisperctl --crash-guard`
    /// (pre-opens `IOPMrootDomain` before `READY\n` and uses shared `flock`, R3-1 / R3-3).
    /// When bundled `crisperctl` is absent, returns an unarmable guard (`arm() == false`) so
    /// global sleep disable is safely refused instead of falling back to an unhandshaked shell.
    static func makeBundled(
        bundle: Bundle = .main,
        lockPath: String = SleepDisableMarkerStore.default.lockURL.path
    ) -> SleepDisableCrashGuard {
        makeBundled(helperPath: resolveBundledCrisperctlPath(bundle: bundle), lockPath: lockPath)
    }

    static func makeBundled(
        helperPath: String?,
        lockPath: String = SleepDisableMarkerStore.default.lockURL.path
    ) -> SleepDisableCrashGuard {
        guard let helperPath else {
            return SleepDisableCrashGuard(
                canResetSelector12: false,
                requiresReadyHandshake: true,
                readyTimeoutSeconds: 1.0
            ) { _ in nil }
        }
        return SleepDisableCrashGuard(
            canResetSelector12: true,
            requiresReadyHandshake: true,
            readyTimeoutSeconds: 1.0
        ) { scope in
            switch scope {
            case .selector12Only:
                return (helperPath, ["--crash-guard", "--lock-file", lockPath])
            case .selector12AndPmset:
                return (helperPath, ["--crash-guard", "--reset-pmset", "--lock-file", lockPath])
            }
        }
    }

    static func resolveBundledCrisperctlPath(bundle: Bundle = .main) -> String? {
        let candidates = [
            bundle.bundleURL.appendingPathComponent("Contents/MacOS/crisperctl").path,
            bundle.executableURL?.deletingLastPathComponent().appendingPathComponent("crisperctl").path
        ].compactMap { $0 }
        let fm = FileManager.default
        for path in candidates where fm.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }

    deinit {
        if !isPreservedForExit {
            disarm()
        }
    }

    var isArmed: Bool {
        guard let process else { return false }
        return process.isRunning
    }

    var childPID: Int32? {
        guard let process, process.isRunning else { return nil }
        return process.processIdentifier
    }

    /// Spawns or transitions the Pipe-EOF watchdog child to `scope` with zero unprotected gap.
    /// Returns `true` only when a running watchdog covers `scope`.
    @discardableResult
    func arm(scope: Scope = .selector12AndPmset) -> Bool {
        isPreservedForExit = false
        if scope == .selector12Only && !canResetSelector12 {
            return false
        }
        if let existing = process, existing.isRunning, armedScope == scope {
            return true
        }
        guard let command = commandProvider(scope),
              let spawned = spawnChild(executablePath: command.executablePath, arguments: command.arguments) else {
            return false
        }

        let previousProcess = process
        let previousPipe = pipe
        process = spawned.process
        pipe = spawned.pipe
        armedScope = scope

        if previousProcess != nil || previousPipe != nil {
            cleanupHandles(
                child: previousProcess,
                childPipe: previousPipe,
                sendTerm: true,
                timeoutSeconds: 1.0
            )
        }
        return true
    }

    /// Cleanly terminates and reaps the watchdog child without triggering its EOF recovery path.
    func disarm(timeoutSeconds: TimeInterval = 1.0) {
        isPreservedForExit = false
        let child = process
        let childPipe = pipe
        process = nil
        pipe = nil
        armedScope = nil
        cleanupHandles(child: child, childPipe: childPipe, sendTerm: true, timeoutSeconds: timeoutSeconds)
    }

    /// Keeps an armed watchdog running through process exit so kernel FD teardown triggers
    /// Pipe-EOF recovery when synchronous shutdown could not verify `SleepDisabled == 0`.
    func preserveArmedForProcessExit() {
        guard isArmed else { return }
        isPreservedForExit = true
    }

    /// Test-only helper: closes the parent's write end WITHOUT terminating the child,
    /// faithfully simulating kernel FD teardown on parent crash / `SIGKILL`, then reaps the child.
    func simulateParentCrashAndWait(timeoutSeconds: TimeInterval = 3.0) -> Int32? {
        if let childPipe = pipe {
            try? childPipe.fileHandleForWriting.close()
            pipe = nil
        }
        guard let child = process else { return nil }
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while child.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        if child.isRunning {
            child.terminate()
            child.waitUntilExit()
        }
        let status = child.terminationStatus
        process = nil
        armedScope = nil
        isPreservedForExit = false
        return status
    }

    private func spawnChild(
        executablePath: String,
        arguments: [String]
    ) -> (process: Process, pipe: Pipe)? {
        let childPipe = Pipe()
        // Ensure the write end is NEVER inherited by the spawned child process (nor any other
        // concurrent subprocess), so parent exit / SIGKILL closes the sole write FD and
        // immediately delivers EOF to the child's stdin read.
        let writeFD = childPipe.fileHandleForWriting.fileDescriptor
        let currentFlags = fcntl(writeFD, F_GETFD)
        if currentFlags >= 0 {
            _ = fcntl(writeFD, F_SETFD, currentFlags | FD_CLOEXEC)
        }

        let readyPipe = requiresReadyHandshake ? Pipe() : nil
        if let readyPipe {
            let readyReadFD = readyPipe.fileHandleForReading.fileDescriptor
            let readyFlags = fcntl(readyReadFD, F_GETFD)
            if readyFlags >= 0 {
                _ = fcntl(readyReadFD, F_SETFD, readyFlags | FD_CLOEXEC)
            }
        }

        let child = Process()
        child.executableURL = URL(fileURLWithPath: executablePath)
        child.arguments = arguments
        child.standardInput = childPipe.fileHandleForReading
        child.standardOutput = readyPipe?.fileHandleForWriting ?? FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        child.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]

        do {
            try child.run()
        } catch {
            try? childPipe.fileHandleForReading.close()
            try? childPipe.fileHandleForWriting.close()
            try? readyPipe?.fileHandleForReading.close()
            try? readyPipe?.fileHandleForWriting.close()
            return nil
        }

        // Parent must close the read end so ONLY the child holds it; parent retains write end.
        try? childPipe.fileHandleForReading.close()
        if let readyPipe {
            try? readyPipe.fileHandleForWriting.close()
            let ready = waitForReadyLine(
                fd: readyPipe.fileHandleForReading.fileDescriptor,
                timeout: readyTimeoutSeconds
            )
            try? readyPipe.fileHandleForReading.close()
            guard ready, child.isRunning else {
                cleanupHandles(child: child, childPipe: childPipe, sendTerm: true, timeoutSeconds: 0.5)
                return nil
            }
        }
        return (child, childPipe)
    }

    /// Reads from the watchdog's stdout pipe with a bounded `poll` timeout until `"READY\n"` arrives (R2-3).
    private func waitForReadyLine(fd: Int32, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(max(0.05, timeout))
        var accumulated = Data()
        var buffer = [UInt8](repeating: 0, count: 64)
        let target = Data("READY\n".utf8)

        while true {
            let remainingMs = Int32(max(1, Int((deadline.timeIntervalSinceNow * 1000.0).rounded())))
            if deadline.timeIntervalSinceNow <= 0 {
                return false
            }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN | POLLHUP | POLLERR), revents: 0)
            let rc = Darwin.poll(&pfd, 1, remainingMs)
            if rc < 0 {
                if errno == EINTR { continue }
                return false
            }
            if rc == 0 {
                return false
            }
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 {
                accumulated.append(contentsOf: buffer.prefix(Int(count)))
                if accumulated.range(of: target) != nil {
                    return true
                }
                if accumulated.count > 256 {
                    return false
                }
            } else if count == 0 {
                return accumulated.range(of: target) != nil
            } else if errno != EINTR {
                return false
            }
        }
    }

    private func cleanupHandles(
        child: Process?,
        childPipe: Pipe?,
        sendTerm: Bool,
        timeoutSeconds: TimeInterval = 1.0
    ) {
        if sendTerm, let child, child.isRunning {
            child.terminate()
            let deadline = Date().addingTimeInterval(timeoutSeconds)
            while child.isRunning && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
            if child.isRunning {
                kill(child.processIdentifier, SIGKILL)
            }
        }

        if let childPipe {
            try? childPipe.fileHandleForWriting.close()
        }

        if let child {
            if child.isRunning {
                let deadline = Date().addingTimeInterval(0.5)
                while child.isRunning && Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.01)
                }
            }
            if !child.isRunning {
                child.waitUntilExit()
            }
        }
    }
}

/// Pure, testable failure modes for closed-display `pmset` / CrashGuard arbitration.
enum ClamshellPmsetError: Error, Equatable, Sendable {
    case notAuthorized
    case authorizationCancelled
    case crashGuardUnavailable
    case markerPersistenceFailed
    case executionFailed(String)
    case verificationFailed(liveState: Bool?)

    var userFacingMessage: String {
        switch self {
        case .notAuthorized:
            return "One-time administrator authorization is required."
        case .authorizationCancelled:
            return "Administrator authorization was canceled."
        case .crashGuardUnavailable:
            return "Closed-Display crash guard could not start; global sleep disable was skipped."
        case .markerPersistenceFailed:
            return "Could not durably persist Closed-Display recovery marker; global sleep disable was skipped."
        case let .executionFailed(message):
            return message
        case let .verificationFailed(liveState):
            if liveState == true {
                return "macOS still reports SleepDisabled=1 after attempting to restore sleep."
            }
            return "Could not confirm SleepDisabled=0 via pmset -g."
        }
    }
}

/// Single-queue state machine governing ALL global sleep-disable mutations (`pmset disablesleep`
/// and kernel Selector 12), CrashGuard coverage, readback verification, pre-persisted recovery
/// markers, system-sleep pauses, authorization-removal barriers, and shutdown teardown.
@MainActor
final class ClamshellSleepController {
    struct Dependencies {
        var readManagedFlag: () -> Bool
        var writeManagedFlag: (Bool) -> Bool
        var setSelector12: (Bool) -> Bool
        var armCrashGuard: (SleepDisableCrashGuard.Scope) -> Bool
        var disarmCrashGuard: () -> Void
        var preserveCrashGuardForExit: () -> Void
        var isCrashGuardArmed: () -> Bool
        var canCrashGuardResetSelector12: () -> Bool
        var executePmset: (_ disableSleep: Bool, _ promptIfNeeded: Bool, _ recordError: Bool) async -> Result<Void, ClamshellPmsetError>
        var executePmsetSync: (_ disableSleep: Bool, _ timeout: TimeInterval) -> Bool
        var readSystemSleepDisabled: (_ timeout: TimeInterval) async -> Bool?
        var readSystemSleepDisabledSync: (_ timeout: TimeInterval) -> Bool?
        var drainInFlightPmsetSync: (_ timeout: TimeInterval) -> Void
        var drainPendingOnWithoutSealingSync: ((_ timeout: TimeInterval) -> Bool)? = nil
        var drainAndCheckAllFinishedSync: ((_ timeout: TimeInterval) -> Bool)? = nil
        var isAuthorized: () -> Bool = { true }
        var requestAuthorization: () async -> Result<Void, ClamshellPmsetError> = { .success(()) }
        var onStateChanged: () -> Void = {}
        var onDriftMonitorSync: (_ active: Bool) -> Void = { _ in }
    }

    private let deps: Dependencies
    let onLaunchRegistry: InFlightProcessRegistry

    private(set) var leaseArbiter = ClamshellLeaseArbiter()
    private(set) var clamshellSleepDisabled = false
    private(set) var isSystemSleepDisabled = false
    private(set) var needsClosedDisplayAuthorization = false
    private(set) var lastClosedDisplayError: String?
    private(set) var isSystemSleeping = false
    private(set) var isTerminationPrepared = false
    private(set) var isShuttingDown = false
    private(set) var isAuthorizationRemovalInProgress = false
    private(set) var activeDispatchOnEpoch: UInt64?
    private var hasUnconfirmedPmsetWrite = false
    private var didCompleteShutdown = false
    private var lastShutdownConfirmed = false

    private var operationLocked = false
    private var operationWaiters: [CheckedContinuation<Void, Never>] = []
    private var reconcilePumpTask: Task<Void, Never>?
    private var pendingPromptIfNeeded = false
    private var needsAnotherReconcilePass = false

    var isOperationRunning: Bool {
        operationLocked || reconcilePumpTask != nil
    }

    var canStartSleepDisableOn: Bool {
        !isShuttingDown
            && !isTerminationPrepared
            && !isAuthorizationRemovalInProgress
            && !isSystemSleeping
            && leaseArbiter.effectiveDisableSleep
    }

    private var hasPendingPmsetRecoveryState: Bool {
        isSystemSleepDisabled || deps.readManagedFlag() || hasUnconfirmedPmsetWrite
    }

    init(
        dependencies: Dependencies,
        onLaunchRegistry: InFlightProcessRegistry = InFlightProcessRegistry()
    ) {
        self.deps = dependencies
        self.onLaunchRegistry = onLaunchRegistry
        self.onLaunchRegistry.setCanStartOn(false)
    }

    private func syncOnLaunchGate(invalidate: Bool) {
        if invalidate || !canStartSleepDisableOn {
            onLaunchRegistry.invalidateOnEpoch(canStartOn: canStartSleepDisableOn, terminatePendingOn: true)
        } else {
            onLaunchRegistry.setCanStartOn(true)
        }
    }

    // MARK: - Single FIFO Serialization Lock

    private func withOperationLock<T>(_ operation: () async -> T) async -> T {
        if operationLocked {
            await withCheckedContinuation { continuation in
                operationWaiters.append(continuation)
            }
        }
        operationLocked = true
        defer {
            if !operationWaiters.isEmpty {
                let next = operationWaiters.removeFirst()
                next.resume()
            } else {
                operationLocked = false
            }
        }
        return await operation()
    }

    // MARK: - Lease & Event Entrypoints

    func setSmartDummyLease(_ active: Bool) {
        leaseArbiter.smartDummyClamshellLease = active
        syncOnLaunchGate(invalidate: !leaseArbiter.effectiveDisableSleep)
        reconcileRequested(promptIfNeeded: false)
    }

    func setKeepAwakeLease(_ active: Bool, promptIfNeeded: Bool = false) {
        let changed = leaseArbiter.keepAwakeClamshellLease != active
        leaseArbiter.keepAwakeClamshellLease = active
        syncOnLaunchGate(invalidate: !leaseArbiter.effectiveDisableSleep)
        guard changed || (active && !isSystemSleepDisabled && (promptIfNeeded || !needsClosedDisplayAuthorization)) else {
            deps.onStateChanged()
            return
        }
        reconcileRequested(promptIfNeeded: promptIfNeeded)
    }

    func clearKeepAwakeLeaseForShutdown() {
        leaseArbiter.keepAwakeClamshellLease = false
        syncOnLaunchGate(invalidate: true)
    }

    func authorizeClosedDisplayMode() {
        guard leaseArbiter.effectiveDisableSleep else { return }
        reconcileRequested(promptIfNeeded: true)
    }

    func handleAuthorizationUpdated() {
        guard !isShuttingDown && !isTerminationPrepared && !isAuthorizationRemovalInProgress else { return }
        if leaseArbiter.effectiveDisableSleep {
            reconcileRequested(promptIfNeeded: false)
        } else {
            needsClosedDisplayAuthorization = false
            lastClosedDisplayError = nil
            deps.onStateChanged()
        }
    }

    /// Re-asserts Selector 12 synchronously only when allowed by lifecycle barriers and protected
    /// by an armed Selector-12-capable CrashGuard.
    @discardableResult
    func reinforceSelector12IfArmed() -> Bool {
        guard !isShuttingDown, !isTerminationPrepared, !isAuthorizationRemovalInProgress, !isSystemSleeping else {
            return false
        }
        guard clamshellSleepDisabled || leaseArbiter.effectiveDisableSleep else { return false }
        return engageSelector12WithCrashGuard()
    }

    /// Resets stale kernel Selector 12 at startup when no lease requires it.
    func resetStaleSelector12IfNeeded() {
        guard !clamshellSleepDisabled && !leaseArbiter.effectiveDisableSleep else { return }
        _ = deps.setSelector12(false)
    }

    /// Waits for any queued reconciliation pass to finish (used by drift heal and unit tests).
    func waitForIdle() async {
        while let task = reconcilePumpTask {
            await task.value
        }
        await withOperationLock {}
    }

    // MARK: - System Sleep / Wake Barrier (P1-2)

    func handleSystemWillSleep() {
        isSystemSleeping = true
        syncOnLaunchGate(invalidate: true)
        deps.onDriftMonitorSync(false)
        deps.onStateChanged()
    }

    func handleSystemHasPoweredOn() {
        isSystemSleeping = false
        syncOnLaunchGate(invalidate: false)
        guard !isShuttingDown && !isTerminationPrepared && !isAuthorizationRemovalInProgress else { return }
        deps.onDriftMonitorSync(leaseArbiter.effectiveDisableSleep)
        if leaseArbiter.effectiveDisableSleep {
            reconcileRequested(promptIfNeeded: false)
        }
        deps.onStateChanged()
    }

    // MARK: - Startup Orphan Recovery (P1-1 & P1-2)

    @discardableResult
    func recoverOrphanedSleepDisabled() async -> Bool {
        await withOperationLock {
            guard !self.isShuttingDown,
                  !self.isTerminationPrepared,
                  !self.isAuthorizationRemovalInProgress,
                  !self.leaseArbiter.effectiveDisableSleep,
                  self.deps.readManagedFlag() else {
                return true
            }
            let liveDisabled = await self.deps.readSystemSleepDisabled(2.0)
            guard !self.isShuttingDown,
                  !self.isTerminationPrepared,
                  !self.isAuthorizationRemovalInProgress,
                  !self.leaseArbiter.effectiveDisableSleep else {
                return false
            }
            let stillManaged = self.deps.readManagedFlag()
            if self.leaseArbiter.shouldRunStartupOrphanCleanup(
                managedSleepDisabledFlag: stillManaged,
                systemSleepDisabled: liveDisabled
            ) {
                let res = await self.performDisableSleepOffLocked()
                return (try? res.get()) != nil
            }
            if liveDisabled == false && !self.leaseArbiter.effectiveDisableSleep {
                self.isSystemSleepDisabled = false
                self.hasUnconfirmedPmsetWrite = false
                _ = self.deps.writeManagedFlag(false)
                self.syncCrashGuardAfterPmsetConfirmedOff()
                self.deps.onStateChanged()
                return true
            }
            return false
        }
    }

    // MARK: - Drift Heal (P1-2)

    func healDetectedExternalDrift() async -> Bool {
        guard !isShuttingDown,
              !isTerminationPrepared,
              !isAuthorizationRemovalInProgress,
              !isSystemSleeping,
              leaseArbiter.effectiveDisableSleep else {
            return false
        }
        return await withOperationLock {
            guard !self.isShuttingDown,
                  !self.isTerminationPrepared,
                  !self.isAuthorizationRemovalInProgress,
                  !self.isSystemSleeping,
                  self.leaseArbiter.effectiveDisableSleep else {
                return false
            }
            self.isSystemSleepDisabled = false
            _ = self.engageSelector12WithCrashGuard()
            await self.performDisableSleepOnLocked(shouldPrompt: false)
            return self.isSystemSleepDisabled
        }
    }

    // MARK: - Authorization Removal Barrier (P1-1 & P1-2)

    /// Freezes new ON writes, waits for any in-flight ON/OFF operation to finish, restores
    /// `SleepDisabled == 0` with mandatory readback verification, and ONLY succeeds once
    /// `SleepDisabled == false` is confirmed. On failure, keeps `managedFlag` and CrashGuard armed
    /// so the caller MUST refuse to delete the sudoers file.
    func prepareForAuthorizationRemoval() async -> Result<Void, ClamshellPmsetError> {
        isAuthorizationRemovalInProgress = true
        syncOnLaunchGate(invalidate: true)
        pendingPromptIfNeeded = false
        needsAnotherReconcilePass = false
        deps.onDriftMonitorSync(false)
        deps.onStateChanged()

        return await withOperationLock {
            if self.clamshellSleepDisabled {
                let cleared = self.deps.setSelector12(false)
                if cleared {
                    self.clamshellSleepDisabled = false
                }
            }
            let needsRestore = self.isSystemSleepDisabled || self.deps.readManagedFlag()
            guard needsRestore else {
                if !self.clamshellSleepDisabled {
                    self.deps.disarmCrashGuard()
                }
                self.deps.onStateChanged()
                return .success(())
            }
            let result = await self.performDisableSleepOffLocked()
            if case let .failure(error) = result {
                self.lastClosedDisplayError = error.userFacingMessage
                self.deps.onStateChanged()
                return .failure(error)
            }
            self.lastClosedDisplayError = nil
            self.deps.onStateChanged()
            return .success(())
        }
    }

    /// Unfreezes the authorization-removal barrier after sudoers uninstall finishes or aborts.
    func finishAuthorizationRemoval(succeeded: Bool) {
        isAuthorizationRemovalInProgress = false
        syncOnLaunchGate(invalidate: false)
        if succeeded {
            if leaseArbiter.effectiveDisableSleep {
                reconcileRequested(promptIfNeeded: false)
            } else {
                needsClosedDisplayAuthorization = false
                lastClosedDisplayError = nil
                deps.onStateChanged()
            }
        } else {
            deps.onDriftMonitorSync(leaseArbiter.effectiveDisableSleep && !isSystemSleeping)
            deps.onStateChanged()
        }
    }

    // MARK: - Reversible Pre-Termination & Synchronous Final Shutdown (P1-1..3 / R4-1 / R4-6)

    /// R4-6: Reversible sleep-safety preparation run inside `applicationShouldTerminate` BEFORE
    /// display rescue. Restores `SleepDisabled=0` and Selector 12 `0` and pauses new ON launches
    /// WITHOUT permanently sealing `onLaunchRegistry` or dropping leases so a cancelled quit can
    /// roll back cleanly via `resumeAfterCancelledTermination()`.
    @discardableResult
    func prepareForTermination(
        drainTimeout: TimeInterval = 0.6,
        pmsetTimeout: TimeInterval = 1.5,
        readbackTimeout: TimeInterval = 1.0
    ) -> Bool {
        if didCompleteShutdown {
            return lastShutdownConfirmed
        }
        isTerminationPrepared = true
        syncOnLaunchGate(invalidate: true)
        pendingPromptIfNeeded = false
        needsAnotherReconcilePass = false
        deps.onDriftMonitorSync(false)
        reconcilePumpTask?.cancel()
        reconcilePumpTask = nil

        let drainedAll: Bool
        if let drainHook = deps.drainPendingOnWithoutSealingSync {
            drainedAll = drainHook(drainTimeout)
        } else {
            drainedAll = onLaunchRegistry.drainPendingOnWithoutSealingSync(timeout: drainTimeout)
        }
        return runSyncSleepRestorationPass(
            drainedAll: drainedAll,
            pmsetTimeout: pmsetTimeout,
            readbackTimeout: readbackTimeout,
            preserveGuardOnFailure: false
        )
    }

    /// R4-6: Rolls back `prepareForTermination()` when `applicationShouldTerminate` returns
    /// `.terminateCancel`, re-enabling closed-display leases and drift monitoring cleanly.
    func resumeAfterCancelledTermination() {
        guard !isShuttingDown, isTerminationPrepared else { return }
        isTerminationPrepared = false
        syncOnLaunchGate(invalidate: false)
        deps.onDriftMonitorSync(leaseArbiter.effectiveDisableSleep && !isSystemSleeping)
        if leaseArbiter.effectiveDisableSleep && !isSystemSleeping {
            reconcileRequested(promptIfNeeded: false)
        } else {
            deps.onStateChanged()
        }
    }

    /// Irreversible synchronous teardown called once termination is committed (`finalizeShutdown` /
    /// `applicationWillTerminate`). Seals new launches, ensures `SleepDisabled=0` via in-lock OFF +
    /// readback, and preserves CrashGuard for process-exit Pipe-EOF recovery if unconfirmed.
    @discardableResult
    func finalizeShutdown(
        drainTimeout: TimeInterval = 0.6,
        pmsetTimeout: TimeInterval = 1.5,
        readbackTimeout: TimeInterval = 1.0
    ) -> Bool {
        if didCompleteShutdown {
            return lastShutdownConfirmed
        }
        didCompleteShutdown = true
        isShuttingDown = true
        isTerminationPrepared = false
        syncOnLaunchGate(invalidate: true)
        pendingPromptIfNeeded = false
        needsAnotherReconcilePass = false
        deps.onDriftMonitorSync(false)
        reconcilePumpTask?.cancel()
        reconcilePumpTask = nil

        let drainedAll: Bool
        if let drainCheck = deps.drainAndCheckAllFinishedSync {
            drainedAll = drainCheck(drainTimeout)
        } else {
            deps.drainInFlightPmsetSync(drainTimeout)
            drainedAll = onLaunchRegistry.isSealed
                ? (onLaunchRegistry.activeCount == 0)
                : onLaunchRegistry.sealAndDrainOrAbortSync(timeout: drainTimeout)
        }
        if !onLaunchRegistry.isSealed {
            _ = onLaunchRegistry.sealAndDrainOrAbortSync(timeout: drainTimeout)
        }

        leaseArbiter.keepAwakeClamshellLease = false
        leaseArbiter.smartDummyClamshellLease = false
        needsClosedDisplayAuthorization = false
        lastClosedDisplayError = nil

        let confirmed = runSyncSleepRestorationPass(
            drainedAll: drainedAll,
            pmsetTimeout: pmsetTimeout,
            readbackTimeout: readbackTimeout,
            preserveGuardOnFailure: true
        )
        lastShutdownConfirmed = confirmed
        return confirmed
    }

    @discardableResult
    func shutdown(
        drainTimeout: TimeInterval = 0.6,
        pmsetTimeout: TimeInterval = 1.5,
        readbackTimeout: TimeInterval = 1.0
    ) -> Bool {
        finalizeShutdown(
            drainTimeout: drainTimeout,
            pmsetTimeout: pmsetTimeout,
            readbackTimeout: readbackTimeout
        )
    }

    /// Shared synchronous OFF + readback confirmation pass (R4-1 / R4-6).
    /// NEVER clears `managedFlag` or disarms CrashGuard if an in-flight ON timed out draining OR
    /// if the locked `OFF` command itself did not succeed AND readback `SleepDisabled == false`.
    private func runSyncSleepRestorationPass(
        drainedAll: Bool,
        pmsetTimeout: TimeInterval,
        readbackTimeout: TimeInterval,
        preserveGuardOnFailure: Bool
    ) -> Bool {
        let hadSelector12 = clamshellSleepDisabled
        let selector12Cleared: Bool
        if hadSelector12 {
            selector12Cleared = deps.setSelector12(false)
            if selector12Cleared {
                clamshellSleepDisabled = false
            }
        } else {
            _ = deps.setSelector12(false)
            selector12Cleared = true
        }

        let needsPmsetReset = hasPendingPmsetRecoveryState || !drainedAll
        if !needsPmsetReset {
            if selector12Cleared {
                deps.disarmCrashGuard()
            } else if preserveGuardOnFailure {
                deps.preserveCrashGuardForExit()
            }
            deps.onStateChanged()
            return selector12Cleared
        }

        let offSucceeded = deps.executePmsetSync(false, pmsetTimeout)
        let liveDisabled = deps.readSystemSleepDisabledSync(readbackTimeout)
        if offSucceeded && liveDisabled == false && selector12Cleared {
            isSystemSleepDisabled = false
            hasUnconfirmedPmsetWrite = false
            _ = deps.writeManagedFlag(false)
            deps.disarmCrashGuard()
            deps.onStateChanged()
            return true
        }

        // Verification or locked OFF failed/timed out: NEVER clear managedFlag or disarm CrashGuard.
        hasUnconfirmedPmsetWrite = true
        isSystemSleepDisabled = (liveDisabled == true)
        if !deps.isCrashGuardArmed() {
            _ = deps.armCrashGuard(.selector12AndPmset)
        }
        if preserveGuardOnFailure {
            deps.preserveCrashGuardForExit()
        }
        deps.onStateChanged()
        return false
    }

    // MARK: - Private Serialized Reconciliation

    private func reconcileRequested(promptIfNeeded: Bool) {
        guard !isShuttingDown, !isTerminationPrepared, !isAuthorizationRemovalInProgress else { return }

        let target = leaseArbiter.effectiveDisableSleep
        if target {
            if !isSystemSleeping {
                _ = engageSelector12WithCrashGuard()
            }
        } else {
            if clamshellSleepDisabled {
                if deps.setSelector12(false) {
                    clamshellSleepDisabled = false
                }
            }
            needsClosedDisplayAuthorization = false
            lastClosedDisplayError = nil
        }

        deps.onDriftMonitorSync(target && !isSystemSleeping)
        deps.onStateChanged()

        if target && isSystemSleeping {
            return
        }

        if promptIfNeeded {
            pendingPromptIfNeeded = true
        }
        if reconcilePumpTask != nil {
            needsAnotherReconcilePass = true
            return
        }
        reconcilePumpTask = Task { @MainActor [weak self] in
            await self?.runReconcileLoop()
        }
    }

    private func runReconcileLoop() async {
        defer {
            reconcilePumpTask = nil
            deps.onStateChanged()
        }
        while !Task.isCancelled && !isShuttingDown && !isTerminationPrepared && !isAuthorizationRemovalInProgress {
            needsAnotherReconcilePass = false
            let shouldPrompt = pendingPromptIfNeeded
            pendingPromptIfNeeded = false
            let desired = leaseArbiter.effectiveDisableSleep

            await withOperationLock {
                guard !self.isShuttingDown,
                      !self.isTerminationPrepared,
                      !self.isAuthorizationRemovalInProgress else { return }
                if desired {
                    guard !self.isSystemSleeping else { return }
                    await self.performDisableSleepOnLocked(shouldPrompt: shouldPrompt)
                } else {
                    await self.performDisableSleepOffLocked()
                }
            }

            if !needsAnotherReconcilePass
                && !pendingPromptIfNeeded
                && leaseArbiter.effectiveDisableSleep == desired {
                break
            }
        }
    }

    @discardableResult
    private func engageSelector12WithCrashGuard() -> Bool {
        guard deps.canCrashGuardResetSelector12() else {
            return false
        }
        let desiredScope: SleepDisableCrashGuard.Scope =
            hasPendingPmsetRecoveryState ? .selector12AndPmset : .selector12Only
        guard deps.armCrashGuard(desiredScope) else {
            lastClosedDisplayError = ClamshellPmsetError.crashGuardUnavailable.userFacingMessage
            deps.onStateChanged()
            return false
        }
        let ok = deps.setSelector12(true)
        // R2-3: If Selector 12 was already set and a re-assert fails, do NOT falsely clear tracking.
        if ok {
            clamshellSleepDisabled = true
        }
        return ok
    }

    private func performDisableSleepOnLocked(shouldPrompt: Bool) async {
        guard canStartSleepDisableOn else { return }

        if isSystemSleepDisabled {
            _ = deps.armCrashGuard(.selector12AndPmset)
            needsClosedDisplayAuthorization = false
            lastClosedDisplayError = nil
            deps.onStateChanged()
            return
        }

        if shouldPrompt && !deps.isAuthorized() {
            guard await ensureAuthorizedBeforeOnLocked() else { return }
        }

        // P1-3: MUST arm CrashGuard before writing ANY cross-process persistent global state.
        guard deps.armCrashGuard(.selector12AndPmset) else {
            if clamshellSleepDisabled, deps.setSelector12(false) {
                clamshellSleepDisabled = false
            }
            isSystemSleepDisabled = false
            needsClosedDisplayAuthorization = false
            lastClosedDisplayError = ClamshellPmsetError.crashGuardUnavailable.userFacingMessage
            deps.onStateChanged()
            return
        }

        // P1-2 / R2-1 / R3-1: Pre-persist durable recovery marker BEFORE issuing `pmset -a disablesleep 1`.
        // Durable persistence failure MUST abort ON immediately and report an error.
        guard deps.writeManagedFlag(true) else {
            abortOnForMarkerPersistenceFailureLocked()
            return
        }

        // R3-2: Capture atomic `onEpoch` right before dispatching `pmset ON` so `SubprocessRunner`
        // re-verifies eligibility after lock acquisition and right before `Process.run()`.
        syncOnLaunchGate(invalidate: false)
        guard let expectedEpoch = onLaunchRegistry.captureOnEpochIfEligible() else {
            _ = await performDisableSleepOffLocked()
            return
        }
        activeDispatchOnEpoch = expectedEpoch
        let result = await deps.executePmset(true, shouldPrompt, shouldPrompt)
        activeDispatchOnEpoch = nil

        if isShuttingDown || isTerminationPrepared || isAuthorizationRemovalInProgress {
            return
        }

        // R2-2: If `WillSleep` or lease release arrived while ON was in flight, NEVER assert
        // Selector 12 and immediately execute compensating OFF + readback confirmation.
        if isSystemSleeping || !leaseArbiter.effectiveDisableSleep {
            if clamshellSleepDisabled, deps.setSelector12(false) {
                clamshellSleepDisabled = false
            }
            if case .success = result {
                isSystemSleepDisabled = true
            }
            _ = await performDisableSleepOffLocked()
            return
        }

        switch result {
        case .success:
            isSystemSleepDisabled = true
            hasUnconfirmedPmsetWrite = false
            needsClosedDisplayAuthorization = false
            lastClosedDisplayError = nil
            if deps.canCrashGuardResetSelector12() && !clamshellSleepDisabled, deps.setSelector12(true) {
                clamshellSleepDisabled = true
            }
        case let .failure(error):
            await handleDisableSleepOnFailureLocked(error: error)
        }
        deps.onStateChanged()
    }

    /// R2-2: Runs interactive administrator authorization and re-checks sleep/shutdown/lease
    /// gates upon return before any `pmset ON` or Selector 12 write is attempted.
    private func ensureAuthorizedBeforeOnLocked() async -> Bool {
        let authResult = await deps.requestAuthorization()
        if case let .failure(authError) = authResult {
            if authError == .authorizationCancelled || authError == .notAuthorized {
                needsClosedDisplayAuthorization = true
                lastClosedDisplayError = nil
            } else {
                needsClosedDisplayAuthorization = false
                lastClosedDisplayError = authError.userFacingMessage
            }
            deps.onStateChanged()
            return false
        }
        guard canStartSleepDisableOn else {
            if clamshellSleepDisabled, deps.setSelector12(false) {
                clamshellSleepDisabled = false
            }
            syncCrashGuardAfterPmsetConfirmedOff()
            deps.onStateChanged()
            return false
        }
        return true
    }

    private func abortOnForMarkerPersistenceFailureLocked() {
        needsClosedDisplayAuthorization = false
        // R4-3: If a recovery marker or unconfirmed pmset write already exists, NEVER downgrade
        // or disarm the full `.selector12AndPmset` CrashGuard.
        if hasPendingPmsetRecoveryState {
            if !deps.isCrashGuardArmed() {
                _ = deps.armCrashGuard(.selector12AndPmset)
            }
        } else {
            isSystemSleepDisabled = false
            reconcileCrashGuardForSelector12OnlyFallback()
        }
        lastClosedDisplayError = ClamshellPmsetError.markerPersistenceFailed.userFacingMessage
        deps.onStateChanged()
    }

    private func handleDisableSleepOnFailureLocked(error: ClamshellPmsetError) async {
        let liveDisabled = await deps.readSystemSleepDisabled(2.0)
        if liveDisabled == false {
            isSystemSleepDisabled = false
            hasUnconfirmedPmsetWrite = false
            _ = deps.writeManagedFlag(false)
            reconcileCrashGuardForSelector12OnlyFallback()
        } else {
            // Live state is still 1 or unreadable: keep managedFlag=true and full CrashGuard armed!
            hasUnconfirmedPmsetWrite = true
            isSystemSleepDisabled = (liveDisabled == true)
            _ = deps.armCrashGuard(.selector12AndPmset)
        }

        if error == .authorizationCancelled || error == .notAuthorized {
            needsClosedDisplayAuthorization = true
            lastClosedDisplayError = nil
        } else {
            needsClosedDisplayAuthorization = false
            lastClosedDisplayError = error.userFacingMessage
        }
    }

    private func reconcileCrashGuardForSelector12OnlyFallback() {
        // R4-3: Never downgrade to `.selector12Only` or disarm while pmset recovery is pending/unknown.
        if hasPendingPmsetRecoveryState {
            if !deps.isCrashGuardArmed() {
                _ = deps.armCrashGuard(.selector12AndPmset)
            }
            return
        }
        guard clamshellSleepDisabled else {
            deps.disarmCrashGuard()
            return
        }
        // P1-3 / R2-3: Never leave Selector 12 active without an armed Selector-12-capable CrashGuard.
        if deps.canCrashGuardResetSelector12(), deps.armCrashGuard(.selector12Only) {
            return
        }
        if deps.setSelector12(false) {
            clamshellSleepDisabled = false
            deps.disarmCrashGuard()
        } else {
            // R2-3: Kernel Selector 12 clear failed — keep clamshellSleepDisabled=true AND keep
            // any surviving CrashGuard armed so process exit can still recover Selector 12.
            clamshellSleepDisabled = true
            if !deps.isCrashGuardArmed() {
                _ = deps.armCrashGuard(.selector12AndPmset)
            }
        }
    }

    @discardableResult
    private func performDisableSleepOffLocked() async -> Result<Void, ClamshellPmsetError> {
        needsClosedDisplayAuthorization = false
        lastClosedDisplayError = nil

        guard hasPendingPmsetRecoveryState else {
            syncCrashGuardAfterPmsetConfirmedOff()
            deps.onStateChanged()
            return .success(())
        }

        let execResult = await deps.executePmset(false, false, false)

        // P1-1: ALWAYS verify real `pmset -g` readback == false before declaring OFF success.
        let liveDisabled = await deps.readSystemSleepDisabled(2.0)
        if liveDisabled == false {
            isSystemSleepDisabled = false
            hasUnconfirmedPmsetWrite = false
            _ = deps.writeManagedFlag(false)
            syncCrashGuardAfterPmsetConfirmedOff()
            deps.onStateChanged()
            return .success(())
        }

        // Failure or unverified readback: NEVER clear managedFlag and NEVER disarm CrashGuard.
        hasUnconfirmedPmsetWrite = true
        isSystemSleepDisabled = (liveDisabled == true)
        if !deps.isCrashGuardArmed() {
            _ = deps.armCrashGuard(.selector12AndPmset)
        }
        let failureError: ClamshellPmsetError
        if case let .failure(execError) = execResult {
            failureError = execError
        } else {
            failureError = .verificationFailed(liveState: liveDisabled)
        }
        lastClosedDisplayError = failureError.userFacingMessage
        deps.onStateChanged()
        return .failure(failureError)
    }

    private func syncCrashGuardAfterPmsetConfirmedOff() {
        if clamshellSleepDisabled {
            reconcileCrashGuardForSelector12OnlyFallback()
        } else {
            deps.disarmCrashGuard()
        }
    }
}
