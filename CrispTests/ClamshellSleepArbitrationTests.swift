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
}
