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
    case unreadable
    case inSync
    case healedDrift
    case healAttemptedFailed
}

/// Low-overhead periodic and wake-triggered external drift monitor for `pmset disablesleep`.
///
/// Schedules a timer ONLY while `effectiveDisableSleep` is true (60s interval, 10s tolerance by
/// default) and invalidates it immediately upon lease release or `stop()`. All system probes and
/// healing actions are injected so unit tests exercise drift recovery deterministically without sudo.
@MainActor
final class ClamshellSleepDriftMonitor {
    static let defaultIntervalSeconds: TimeInterval = 60.0
    static let defaultToleranceSeconds: TimeInterval = 10.0
    static let defaultDebounceSeconds: TimeInterval = 2.0

    struct Dependencies {
        var isLeaseActive: () -> Bool
        var isReconcileRunning: () -> Bool
        var isAwaitingAuthorization: () -> Bool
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

    /// Synchronizes timer lifecycle strictly with `effectiveDisableSleep`.
    func syncTimer(leaseActive: Bool) {
        if leaseActive {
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
        guard dependencies.isLeaseActive() else {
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
            timer?.invalidate()
            timer = nil
            return .skippedInactiveLease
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
            timer?.invalidate()
            timer = nil
            return .skippedInactiveLease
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
}

/// Zero-CPU, zero-polling, PID-reuse-proof Pipe-EOF crash guard child process.
///
/// While armed, the parent holds the write end of an anonymous pipe open and the child blocks
/// inside kernel `read(0, ...)`. If the parent crashes or receives `SIGKILL`, the kernel closes
/// the write end immediately, delivering EOF to the child which runs
/// `/usr/bin/sudo -n /usr/bin/pmset -a disablesleep 0` and exits within milliseconds.
///
/// On normal disarm/shutdown, the parent sends `SIGTERM` first (caught by `trap 'exit 0'`),
/// closes the write end, and reaps the child synchronously so no zombie remains.
final class SleepDisableCrashGuard {
    private let executablePath: String
    private let arguments: [String]
    private var process: Process?
    private var pipe: Pipe?

    init(
        executablePath: String = "/bin/sh",
        arguments: [String] = ["-c", PrivilegedHelperCommand.crashGuardShellScript]
    ) {
        self.executablePath = executablePath
        self.arguments = arguments
    }

    deinit {
        disarm()
    }

    var isArmed: Bool {
        guard let process else { return false }
        return process.isRunning
    }

    var childPID: Int32? {
        guard let process, process.isRunning else { return nil }
        return process.processIdentifier
    }

    /// Spawns the Pipe-EOF watchdog child if not already armed. Returns `true` if armed.
    @discardableResult
    func arm() -> Bool {
        if let existing = process, existing.isRunning {
            return true
        }
        // Clean up any stale exited handle before spawning fresh.
        cleanupHandles(sendTerm: false)

        let childPipe = Pipe()
        // Ensure the write end is NEVER inherited by the spawned child process (nor any other
        // concurrent subprocess), so parent exit / SIGKILL closes the sole write FD and
        // immediately delivers EOF to the child's stdin read.
        let writeFD = childPipe.fileHandleForWriting.fileDescriptor
        let currentFlags = fcntl(writeFD, F_GETFD)
        if currentFlags >= 0 {
            _ = fcntl(writeFD, F_SETFD, currentFlags | FD_CLOEXEC)
        }

        let child = Process()
        child.executableURL = URL(fileURLWithPath: executablePath)
        child.arguments = arguments
        child.standardInput = childPipe.fileHandleForReading
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        child.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]

        do {
            try child.run()
        } catch {
            try? childPipe.fileHandleForReading.close()
            try? childPipe.fileHandleForWriting.close()
            return false
        }

        // Parent must close the read end so ONLY the child holds it; parent retains write end.
        try? childPipe.fileHandleForReading.close()
        process = child
        pipe = childPipe
        return true
    }

    /// Cleanly terminates and reaps the watchdog child without triggering its EOF recovery path.
    func disarm(timeoutSeconds: TimeInterval = 1.0) {
        cleanupHandles(sendTerm: true, timeoutSeconds: timeoutSeconds)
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
        return status
    }

    private func cleanupHandles(sendTerm: Bool, timeoutSeconds: TimeInterval = 1.0) {
        let child = process
        let childPipe = pipe
        process = nil
        pipe = nil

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
