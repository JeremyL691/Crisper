import Darwin
import XCTest

final class ClamshellSleepArbitrationTests: XCTestCase {
    func testDualLeaseOrAggregationPreservesKeepAwakeAcrossSmartDummyAndFakeHDMIHotplug() {
        var arbiter = ClamshellLeaseArbiter()
        XCTAssertFalse(arbiter.effectiveDisableSleep)

        // Scenario A: Physical Fake HDMI plugged in, Smart Dummy OFF, Keep Awake ON.
        arbiter.keepAwakeClamshellLease = true
        arbiter.smartDummyClamshellLease = false
        XCTAssertTrue(arbiter.effectiveDisableSleep)

        // Scenario B: Smart Dummy also engages when Fake HDMI is unplugged.
        arbiter.smartDummyClamshellLease = true
        XCTAssertTrue(arbiter.effectiveDisableSleep)

        // Hot-plugging Fake HDMI back in causes Smart Dummy to yield/release its lease:
        // Keep Awake's lease MUST keep effectiveDisableSleep == true without dropping sleep guard.
        arbiter.smartDummyClamshellLease = false
        XCTAssertTrue(arbiter.effectiveDisableSleep)

        // Turning Keep Awake off while Smart Dummy is still active keeps Smart Dummy protected.
        arbiter.smartDummyClamshellLease = true
        arbiter.keepAwakeClamshellLease = false
        XCTAssertTrue(arbiter.effectiveDisableSleep)

        // Only when BOTH leases are off should effectiveDisableSleep revert to false.
        arbiter.smartDummyClamshellLease = false
        XCTAssertFalse(arbiter.effectiveDisableSleep)
    }

    func testStartupOrphanCleanupPredicate() {
        var arbiter = ClamshellLeaseArbiter()

        // Never clean up when Crisper never owned SleepDisabled.
        XCTAssertFalse(arbiter.shouldRunStartupOrphanCleanup(
            managedSleepDisabledFlag: false,
            systemSleepDisabled: true
        ))
        // Already restored to 0 -> no redundant pmset call needed.
        XCTAssertFalse(arbiter.shouldRunStartupOrphanCleanup(
            managedSleepDisabledFlag: true,
            systemSleepDisabled: false
        ))
        // Orphaned disablesleep 1 left by prior crash -> MUST clean up.
        XCTAssertTrue(arbiter.shouldRunStartupOrphanCleanup(
            managedSleepDisabledFlag: true,
            systemSleepDisabled: true
        ))
        // Unreadable pmset output with managed flag set -> conservatively clean up.
        XCTAssertTrue(arbiter.shouldRunStartupOrphanCleanup(
            managedSleepDisabledFlag: true,
            systemSleepDisabled: nil
        ))

        // Active lease at startup -> never tear down.
        arbiter.keepAwakeClamshellLease = true
        XCTAssertFalse(arbiter.shouldRunStartupOrphanCleanup(
            managedSleepDisabledFlag: true,
            systemSleepDisabled: true
        ))
    }

    func testCrashGuardNormalDisarmDoesNotRunRecoveryAndReapsChild() {
        let markerURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("crisper-guard-normal-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: markerURL) }

        let script =
            "trap 'exit 0' TERM INT; while IFS= read -r line || [ -n \"$line\" ]; do :; done; "
            + "/usr/bin/touch '\(markerURL.path)'"
        let guardProcess = SleepDisableCrashGuard(arguments: ["-c", script])

        XCTAssertTrue(guardProcess.arm())
        XCTAssertTrue(guardProcess.isArmed)
        let pid = guardProcess.childPID
        XCTAssertNotNil(pid)

        // Allow /bin/sh to install its signal trap and block inside stdin read().
        Thread.sleep(forTimeInterval: 0.08)
        XCTAssertFalse(FileManager.default.fileExists(atPath: markerURL.path))

        guardProcess.disarm(timeoutSeconds: 1.5)
        XCTAssertFalse(guardProcess.isArmed)
        XCTAssertNil(guardProcess.childPID)
        if let pid {
            XCTAssertNotEqual(kill(pid, 0), 0, "Crash guard child process should be reaped on disarm")
        }
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: markerURL.path),
            "Normal disarm must NOT fire the EOF recovery command"
        )
    }

    func testCrashGuardPipeEOFSimulatingParentCrashTriggersRecoveryImmediately() {
        let markerURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("crisper-guard-eof-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: markerURL) }

        let script =
            "trap 'exit 0' TERM INT; while IFS= read -r line || [ -n \"$line\" ]; do :; done; "
            + "/usr/bin/touch '\(markerURL.path)'"
        let guardProcess = SleepDisableCrashGuard(arguments: ["-c", script])

        XCTAssertTrue(guardProcess.arm())
        XCTAssertTrue(guardProcess.isArmed)
        Thread.sleep(forTimeInterval: 0.08)
        XCTAssertFalse(FileManager.default.fileExists(atPath: markerURL.path))

        // Closing the parent pipe write end without SIGTERM simulates kernel cleanup on SIGKILL/crash.
        let status = guardProcess.simulateParentCrashAndWait(timeoutSeconds: 3.0)
        XCTAssertEqual(status, 0)
        XCTAssertFalse(guardProcess.isArmed)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: markerURL.path),
            "Pipe EOF must immediately invoke the crash recovery command"
        )
    }

    @MainActor
    func testDriftMonitorHealsExternalDriftWhileLeaseActive() async {
        var leaseActive = true
        var cachedSleepDisabled = true
        var liveSleepDisabled: Bool? = false
        var appliedActions: [PrivilegedAction] = []
        var crashGuardArmCount = 0

        let monitor = ClamshellSleepDriftMonitor(
            dependencies: .init(
                isLeaseActive: { leaseActive },
                isReconcileRunning: { false },
                isAwaitingAuthorization: { false },
                readSystemSleepDisabled: { liveSleepDisabled },
                ensureCrashGuardArmed: { crashGuardArmCount += 1 },
                healDetectedDrift: {
                    cachedSleepDisabled = false
                    appliedActions.append(.setSleepDisabled(true))
                    liveSleepDisabled = true
                    cachedSleepDisabled = true
                    crashGuardArmCount += 1
                    return true
                }
            )
        )
        defer { monitor.stop() }

        monitor.syncTimer(leaseActive: leaseActive)
        XCTAssertTrue(monitor.isTimerScheduled)

        let outcome = await monitor.runCheckNow()
        XCTAssertEqual(outcome, .healedDrift)
        XCTAssertEqual(appliedActions, [.setSleepDisabled(true)])
        XCTAssertTrue(cachedSleepDisabled)
        XCTAssertEqual(liveSleepDisabled, true)
        XCTAssertEqual(crashGuardArmCount, 1)

        // Follow-up check now sees SleepDisabled == 1 and performs zero extra pmset writes.
        let secondOutcome = await monitor.runCheckNow()
        XCTAssertEqual(secondOutcome, .inSync)
        XCTAssertEqual(appliedActions.count, 1)
        XCTAssertEqual(crashGuardArmCount, 2)

        leaseActive = false
        monitor.syncTimer(leaseActive: leaseActive)
        XCTAssertFalse(monitor.isTimerScheduled)
    }

    @MainActor
    func testDriftMonitorSkipsRedundantWriteWhenSystemInSync() async {
        var appliedActions: [PrivilegedAction] = []
        var crashGuardArmCount = 0

        let monitor = ClamshellSleepDriftMonitor(
            dependencies: .init(
                isLeaseActive: { true },
                isReconcileRunning: { false },
                isAwaitingAuthorization: { false },
                readSystemSleepDisabled: { true },
                ensureCrashGuardArmed: { crashGuardArmCount += 1 },
                healDetectedDrift: {
                    appliedActions.append(.setSleepDisabled(true))
                    return true
                }
            )
        )
        defer { monitor.stop() }

        let outcome = await monitor.runCheckNow()
        XCTAssertEqual(outcome, .inSync)
        XCTAssertTrue(appliedActions.isEmpty)
        XCTAssertEqual(crashGuardArmCount, 1)
    }

    @MainActor
    func testDriftMonitorSkipsAndStopsTimerWhenLeaseInactive() async {
        var readCount = 0
        var appliedActions: [PrivilegedAction] = []

        let monitor = ClamshellSleepDriftMonitor(
            dependencies: .init(
                isLeaseActive: { false },
                isReconcileRunning: { false },
                isAwaitingAuthorization: { false },
                readSystemSleepDisabled: {
                    readCount += 1
                    return false
                },
                ensureCrashGuardArmed: {},
                healDetectedDrift: {
                    appliedActions.append(.setSleepDisabled(true))
                    return true
                }
            )
        )
        defer { monitor.stop() }

        monitor.syncTimer(leaseActive: false)
        XCTAssertFalse(monitor.isTimerScheduled)
        XCTAssertFalse(monitor.scheduleEventCheck())

        let outcome = await monitor.runCheckNow()
        XCTAssertEqual(outcome, .skippedInactiveLease)
        XCTAssertEqual(readCount, 0)
        XCTAssertTrue(appliedActions.isEmpty)
        XCTAssertFalse(monitor.isTimerScheduled)
    }

    @MainActor
    func testDriftMonitorTimerLifecycleAndEventDebounce() async {
        var leaseActive = true
        var reconcileRunning = false
        var awaitingAuth = false
        var now: CFAbsoluteTime = 100.0
        var readCount = 0

        let monitor = ClamshellSleepDriftMonitor(
            intervalSeconds: 0.05,
            toleranceSeconds: 0.01,
            debounceSeconds: 2.0,
            nowProvider: { now },
            dependencies: .init(
                isLeaseActive: { leaseActive },
                isReconcileRunning: { reconcileRunning },
                isAwaitingAuthorization: { awaitingAuth },
                readSystemSleepDisabled: {
                    readCount += 1
                    return true
                },
                ensureCrashGuardArmed: {},
                healDetectedDrift: { true }
            )
        )
        defer { monitor.stop() }

        // Busy reconcile & awaiting-auth states must never invoke pmset probes or writes.
        reconcileRunning = true
        let busyOutcome = await monitor.runCheckNow()
        XCTAssertEqual(busyOutcome, .skippedBusy)
        XCTAssertEqual(readCount, 0)

        reconcileRunning = false
        awaitingAuth = true
        let authOutcome = await monitor.runCheckNow()
        XCTAssertEqual(authOutcome, .skippedAwaitingAuthorization)
        XCTAssertEqual(readCount, 0)
        awaitingAuth = false

        // Rapid wake event checks within debounce window collapse to one probe.
        XCTAssertTrue(monitor.scheduleEventCheck())
        _ = await monitor.runCheckNow()
        XCTAssertEqual(readCount, 1)
        now = 101.0
        XCTAssertFalse(monitor.scheduleEventCheck())
        now = 102.5
        XCTAssertTrue(monitor.scheduleEventCheck())
        _ = await monitor.runCheckNow()
        XCTAssertEqual(readCount, 2)

        // Timer activates only while lease is held, and cleanly invalidates on release and stop().
        monitor.syncTimer(leaseActive: true)
        XCTAssertTrue(monitor.isTimerScheduled)
        leaseActive = false
        monitor.syncTimer(leaseActive: false)
        XCTAssertFalse(monitor.isTimerScheduled)

        leaseActive = true
        monitor.syncTimer(leaseActive: true)
        XCTAssertTrue(monitor.isTimerScheduled)
        monitor.stop()
        XCTAssertFalse(monitor.isTimerScheduled)
        XCTAssertFalse(monitor.isCheckInFlight)
    }

    @MainActor
    func testDriftMonitorPeriodicTimerAutomaticallyHealsDrift() async {
        var liveSleepDisabled: Bool? = false
        var healCount = 0

        let monitor = ClamshellSleepDriftMonitor(
            intervalSeconds: 0.04,
            toleranceSeconds: 0.01,
            dependencies: .init(
                isLeaseActive: { true },
                isReconcileRunning: { false },
                isAwaitingAuthorization: { false },
                readSystemSleepDisabled: { liveSleepDisabled },
                ensureCrashGuardArmed: {},
                healDetectedDrift: {
                    healCount += 1
                    liveSleepDisabled = true
                    return true
                }
            )
        )
        defer { monitor.stop() }

        monitor.syncTimer(leaseActive: true)
        XCTAssertTrue(monitor.isTimerScheduled)

        let deadline = Date().addingTimeInterval(1.5)
        while healCount == 0 && Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }

        XCTAssertEqual(healCount, 1)
        XCTAssertEqual(liveSleepDisabled, true)
        monitor.stop()
        XCTAssertFalse(monitor.isTimerScheduled)
    }
}
