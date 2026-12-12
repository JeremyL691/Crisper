import CoreGraphics
import Darwin
import Foundation
import os
import XCTest

final class AuditR4RegressionTests: XCTestCase {

    // MARK: - R4-1 + R4-2: Never SIGKILL Lock-Holding Executor & In-Lock Compensating OFF

    func testR4_1_And_2_LockHoldingExecutorCompletesOnAndCompensatingOffInsideSameLock() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("crisper-r4-comp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let lockPath = dir.appendingPathComponent("pmset-sleep.lock").path
        let logURL = dir.appendingPathComponent("events.log")
        let cancelledFlag = OSAllocatedUnfairLock(initialState: false)
        let onStarted = DispatchSemaphore(value: 0)

        let executorTask = Task.detached {
            PmsetExecEngine.run(
                config: .init(
                    lockPath: lockPath,
                    arguments: ["-a", "disablesleep", "1"],
                    lockTimeout: 2.0,
                    commandTimeout: 3.0,
                    abortOnStdinEOF: true
                ),
                isCancelled: { cancelledFlag.withLock { $0 } },
                isStdinEOF: { false },
                runCommand: { args, timeout in
                    if args == ["-a", "disablesleep", "1"] {
                        onStarted.signal()
                        return PowerGuardProcess.spawnAndWait(
                            executablePath: "/bin/sh",
                            arguments: ["-c", "sleep 0.2; printf 'ON_DONE\\n' >> '\(logURL.path)'"],
                            timeout: timeout,
                            captureStdout: false,
                            inheritStderr: false
                        ).exitCode
                    }
                    return PowerGuardProcess.spawnAndWait(
                        executablePath: "/bin/sh",
                        arguments: ["-c", "printf 'COMP_OFF_DONE\\n' >> '\(logURL.path)'"],
                        timeout: timeout,
                        captureStdout: false,
                        inheritStderr: false
                    ).exitCode
                },
                readPmsetOutput: { timeout in
                    let res = PowerGuardProcess.spawnAndWait(
                        executablePath: "/bin/sh",
                        arguments: ["-c", "printf 'COMP_READBACK_DONE\\n' >> '\(logURL.path)'; printf 'SleepDisabled 0\\n'"],
                        timeout: timeout,
                        captureStdout: true,
                        inheritStderr: false
                    )
                    return res.stdout
                }
            )
        }

        XCTAssertEqual(onStarted.wait(timeout: .now() + 2.0), .success)
        // Simulate SIGTERM/EOF arriving AFTER ON spawned, while a contending waiter queues on flock.
        cancelledFlag.withLock { $0 = true }

        let waiterTask = Task.detached {
            let fd = PowerGuardLock.acquire(path: lockPath, timeout: 3.0)
            XCTAssertGreaterThanOrEqual(fd, 0)
            defer { PowerGuardLock.release(fd) }
            _ = PowerGuardProcess.spawnAndWait(
                executablePath: "/bin/sh",
                arguments: ["-c", "printf 'WAITER_GOT_LOCK\\n' >> '\(logURL.path)'"],
                timeout: 2.0,
                captureStdout: false,
                inheritStderr: false
            )
        }

        let outcome = await executorTask.value
        await waiterTask.value

        XCTAssertFalse(outcome.abortedBeforeSpawn)
        XCTAssertTrue(outcome.compensatedOffConfirmed, "In-lock compensating OFF + readback must confirm SleepDisabled=0")
        let lines = try String(contentsOf: logURL, encoding: .utf8)
            .split(whereSeparator: \.isNewline)
            .map(String.init)
        XCTAssertEqual(
            lines,
            ["ON_DONE", "COMP_OFF_DONE", "COMP_READBACK_DONE", "WAITER_GOT_LOCK"],
            "Lock must remain held across ON completion, compensating OFF, and readback before any waiter acquires it"
        )
    }

    func testR4_1_AllowForceKillFalseNeverSigkillsLockHoldingChildOnDrainTimeout() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("crisper-r4-nokill-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let startedURL = dir.appendingPathComponent("started")
        let survivedURL = dir.appendingPathComponent("survived")
        let registry = InFlightProcessRegistry()

        // Child traps SIGTERM (simulating --pmset-exec waiting for sudo + compensating OFF) and finishes cleanly.
        let script = "trap '' TERM; touch '\(startedURL.path)'; sleep 0.3; touch '\(survivedURL.path)'"
        let runTask = Task {
            await SubprocessRunner.run(
                SubprocessRequest(
                    executablePath: "/bin/sh",
                    arguments: ["-c", script],
                    timeout: 3.0,
                    captureOutput: false,
                    keepStdinOpenUntilExit: true,
                    allowForceKill: false
                ),
                registry: registry,
                abortOnShutdown: true
            )
        }

        let startDeadline = Date().addingTimeInterval(2.0)
        while !FileManager.default.fileExists(atPath: startedURL.path) && Date() < startDeadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: startedURL.path))

        // Drain with a short timeout (80ms < 300ms): MUST NOT SIGKILL the lock-holding child.
        let drainedInTime = registry.sealAndDrainOrAbortSync(timeout: 0.08)
        XCTAssertFalse(drainedInTime)

        _ = await runTask.value
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: survivedURL.path),
            "Lock-holding executor with allowForceKill=false MUST NOT receive SIGKILL on drain timeout"
        )
    }

    @MainActor
    func testR4_1_ShutdownNeverClearsMarkerOrDisarmsGuardWhenLockedOffFailsAfterDrainTimeout() {
        var managedFlag = true
        var disarmCount = 0
        var preserveCount = 0

        let controller = ClamshellSleepController(
            dependencies: .init(
                readManagedFlag: { managedFlag },
                writeManagedFlag: { managedFlag = $0; return true },
                setSelector12: { _ in true },
                armCrashGuard: { _ in true },
                disarmCrashGuard: { disarmCount += 1 },
                preserveCrashGuardForExit: { preserveCount += 1 },
                isCrashGuardArmed: { true },
                canCrashGuardResetSelector12: { true },
                executePmset: { _, _, _ in .success(()) },
                executePmsetSync: { _, _ in false }, // Locked OFF timed out / failed behind lingering ON
                readSystemSleepDisabled: { _ in false },
                readSystemSleepDisabledSync: { _ in false }, // Stale unlocked readback must NOT clear guard!
                drainInFlightPmsetSync: { _ in },
                drainAndCheckAllFinishedSync: { _ in false }
            )
        )

        XCTAssertFalse(controller.finalizeShutdown())
        XCTAssertTrue(managedFlag, "Must keep managedFlag when locked OFF did not succeed after drain timeout")
        XCTAssertEqual(disarmCount, 0, "Must NOT disarm CrashGuard from stale readback alone")
        XCTAssertEqual(preserveCount, 1)
    }

    // MARK: - R4-3: Never Downgrade or Disarm Full Guard When Recovery Marker/Unknown State Exists

    @MainActor
    func testR4_3_UnknownReadbackThenMarkerFailureNeverDowngradesOrDisarmsFullCrashGuard() async {
        var managedFlag = false
        var allowMarkerWrite = true
        var armedScopes: [SleepDisableCrashGuard.Scope] = []
        var armed = false
        var disarmCount = 0

        let controller = ClamshellSleepController(
            dependencies: .init(
                readManagedFlag: { managedFlag },
                writeManagedFlag: { value in
                    if value && !allowMarkerWrite { return false }
                    managedFlag = value
                    return true
                },
                setSelector12: { _ in true },
                armCrashGuard: { scope in
                    armedScopes.append(scope)
                    armed = true
                    return true
                },
                disarmCrashGuard: { disarmCount += 1; armed = false },
                preserveCrashGuardForExit: {},
                isCrashGuardArmed: { armed },
                canCrashGuardResetSelector12: { true },
                executePmset: { _, _, _ in .failure(.executionFailed("transient sudo error")) },
                executePmsetSync: { _, _ in true },
                readSystemSleepDisabled: { _ in nil }, // Unknown readback -> keeps managedFlag=true & full guard
                readSystemSleepDisabledSync: { _ in nil },
                drainInFlightPmsetSync: { _ in }
            )
        )

        // First attempt: marker persists, pmset fails, readback is unknown (nil) -> keeps managedFlag & full guard.
        controller.setKeepAwakeLease(true, promptIfNeeded: false)
        await controller.waitForIdle()
        XCTAssertTrue(managedFlag)
        XCTAssertTrue(armed)
        XCTAssertEqual(armedScopes.last, .selector12AndPmset)

        // Retry encounters markerPersistenceFailed: MUST keep `.selector12AndPmset`, NEVER downgrade or disarm.
        allowMarkerWrite = false
        let scopesBeforeRetry = armedScopes.count
        _ = await controller.healDetectedExternalDrift()
        await controller.waitForIdle()

        XCTAssertEqual(disarmCount, 0, "Full CrashGuard must NOT be disarmed when marker retry fails")
        XCTAssertTrue(armed)
        XCTAssertTrue(managedFlag)
        let scopesAfterRetry = Array(armedScopes.dropFirst(scopesBeforeRetry))
        XCTAssertFalse(
            scopesAfterRetry.contains(.selector12Only),
            "Full CrashGuard must NOT downgrade to .selector12Only while pmset recovery state is pending/unknown"
        )
    }

    // MARK: - R4-4: Quit Rescue Gate Covers In-Flight Disconnect, SoftReconnect & Smart Dummy Hold

    func testR4_4_QuitPhysicalRescueGateBlocksOnInFlightTransactionsAndSoftReconnectAndDummyHold() {
        // Settled state with >=1 physical display online allows quit without rescue.
        XCTAssertFalse(QuitPhysicalRescueGate.needsRescue(
            isSupported: true, onlinePhysicalCount: 1, hasDisconnectedRecords: true,
            hasSoftReconnectInFlight: false, activeDisconnectTransactionCount: 0, hasActiveSmartDummyHold: false
        ))
        // R5-4: In-flight disconnect / softReconnect / hold MUST still block quit even if 1 display is online right now.
        XCTAssertTrue(QuitPhysicalRescueGate.needsRescue(
            isSupported: true, onlinePhysicalCount: 1, hasDisconnectedRecords: false,
            hasSoftReconnectInFlight: true, activeDisconnectTransactionCount: 1, hasActiveSmartDummyHold: true
        ))
        XCTAssertFalse(QuitPhysicalRescueGate.needsRescue(
            isSupported: true, onlinePhysicalCount: 0, hasDisconnectedRecords: false,
            hasSoftReconnectInFlight: false, activeDisconnectTransactionCount: 0, hasActiveSmartDummyHold: false
        ))
        XCTAssertTrue(QuitPhysicalRescueGate.needsRescue(
            isSupported: true, onlinePhysicalCount: 0, hasDisconnectedRecords: false,
            hasSoftReconnectInFlight: true, activeDisconnectTransactionCount: 0, hasActiveSmartDummyHold: false
        ))
        XCTAssertTrue(QuitPhysicalRescueGate.needsRescue(
            isSupported: true, onlinePhysicalCount: 0, hasDisconnectedRecords: false,
            hasSoftReconnectInFlight: false, activeDisconnectTransactionCount: 1, hasActiveSmartDummyHold: false
        ))
        XCTAssertTrue(QuitPhysicalRescueGate.needsRescue(
            isSupported: true, onlinePhysicalCount: 0, hasDisconnectedRecords: false,
            hasSoftReconnectInFlight: false, activeDisconnectTransactionCount: 0, hasActiveSmartDummyHold: true
        ))
    }

    // MARK: - R4-5: Quit Rescue Preserves ReconnectRequested Input Restore & Single-File Atomic Persistence

    func testR4_5_QuitRescuePreservesReconnectRequestedInputRestoreAndAtomicSingleFileReload() throws {
        struct Record: Codable, Equatable {
            let uuid: String
            let name: String
            let reconnectRequested: Bool?
            let returnInput: UInt16?
        }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("crisper-r4-5-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let stateFileURL = dir.appendingPathComponent("display-reconnect-state.json")

        let suiteName = "com.crisper.tests.r4-5.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Seed legacy UserDefaults to verify backward-compatible first-load migration when JSON does not exist yet.
        let legacyRecord = Record(uuid: "UUID-LEGACY", name: "External 4K", reconnectRequested: true, returnInput: 0x0F)
        defaults.set(try JSONEncoder().encode([legacyRecord]), forKey: "legacy.desired")

        let store = PhysicalDisplayReconnectPolicy.PersistenceStore(
            stateFileURL: stateFileURL,
            userDefaults: defaults,
            desiredKey: "legacy.desired",
            pendingInputRestoresKey: "legacy.pending"
        )
        let migrated = store.loadSnapshot(as: Record.self)
        XCTAssertEqual(migrated.disconnected, [legacyRecord])
        XCTAssertTrue(migrated.pending.isEmpty)

        // Quit rescue removes UUID-LEGACY with reconnectRequested=true & returnInput=0x0F ->
        // MUST preserve PendingInputRestore AND remove disconnected in ONE atomic JSON file write.
        let updated = PhysicalDisplayReconnectPolicy.applyQuitRescueRemoval(
            target: .init(
                uuid: legacyRecord.uuid,
                name: legacyRecord.name,
                reconnectRequested: legacyRecord.reconnectRequested,
                returnInput: legacyRecord.returnInput
            ),
            currentPending: migrated.pending,
            currentDisconnected: migrated.disconnected,
            recordUUID: \.uuid,
            persistSnapshot: { pending, disconnected in
                store.persistReconnectTransition(pending: pending, disconnected: disconnected)
            }
        )
        XCTAssertTrue(updated.saved)
        XCTAssertEqual(updated.pending, [.init(uuid: "UUID-LEGACY", name: "External 4K", returnInput: 0x0F)])
        XCTAssertTrue(updated.disconnected.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stateFileURL.path))

        // Reload from a brand-new PersistenceStore instance (no legacy defaults) to prove single-file durability.
        let emptySuite = "com.crisper.tests.r4-5-reload.\(UUID().uuidString)"
        let emptyDefaults = try XCTUnwrap(UserDefaults(suiteName: emptySuite))
        defer { emptyDefaults.removePersistentDomain(forName: emptySuite) }

        let reloaded = PhysicalDisplayReconnectPolicy.PersistenceStore(
            stateFileURL: stateFileURL,
            userDefaults: emptyDefaults,
            desiredKey: "legacy.desired",
            pendingInputRestoresKey: "legacy.pending"
        ).loadSnapshot(as: Record.self)
        XCTAssertEqual(reloaded.pending, [.init(uuid: "UUID-LEGACY", name: "External 4K", returnInput: 0x0F)])
        XCTAssertTrue(reloaded.disconnected.isEmpty)
    }

    // MARK: - R4-6: Cancelled Termination Rolls Back Keep Awake & ClamshellGuard Without Sealing

    @MainActor
    func testR4_6_CancelledTerminationRollsBackAndAllowsClamshellGuardToResumeNormally() async {
        var managedFlag = false
        var liveSleepDisabled: Bool? = false
        var pmsetCalls: [Bool] = []
        var syncOffCalls = 0
        var finalized = false
        let registry = InFlightProcessRegistry()

        let controller = ClamshellSleepController(
            dependencies: .init(
                readManagedFlag: { managedFlag },
                writeManagedFlag: { managedFlag = $0; return true },
                setSelector12: { _ in true },
                armCrashGuard: { _ in true },
                disarmCrashGuard: {},
                preserveCrashGuardForExit: {},
                isCrashGuardArmed: { true },
                canCrashGuardResetSelector12: { true },
                executePmset: { disable, _, _ in
                    pmsetCalls.append(disable)
                    liveSleepDisabled = disable
                    return .success(())
                },
                executePmsetSync: { disable, _ in
                    if !disable { syncOffCalls += 1; liveSleepDisabled = false }
                    return true
                },
                readSystemSleepDisabled: { _ in liveSleepDisabled },
                readSystemSleepDisabledSync: { _ in liveSleepDisabled },
                drainInFlightPmsetSync: { _ in }
            ),
            onLaunchRegistry: registry
        )

        // Activate Keep Awake closed-display lease first.
        controller.setKeepAwakeLease(true, promptIfNeeded: false)
        await controller.waitForIdle()
        XCTAssertTrue(controller.isSystemSleepDisabled)
        XCTAssertEqual(pmsetCalls, [true])

        // Simulate applicationShouldTerminate where physical rescue fails -> .terminateCancel + rollback.
        let decision = AppShouldTerminateCoordinator.evaluate(.init(
            prepareKeepAwake: {},
            prepareClamshellGuard: { _ = controller.prepareForTermination() },
            needsPhysicalRescue: { true },
            rescuePhysicalDisplayAndVerifyOnline: { false },
            finalizeKeepAwake: { finalized = true },
            finalizeClamshellGuard: { _ = controller.finalizeShutdown() },
            resumeAfterCancel: { controller.resumeAfterCancelledTermination() },
            onRescueFailed: {}
        ))

        XCTAssertEqual(decision, .terminateCancel)
        XCTAssertFalse(finalized, "Cancelled termination must NOT invoke irreversible finalize")
        XCTAssertEqual(syncOffCalls, 1, "Pre-termination preparation must restore SleepDisabled=0 before rescue")
        XCTAssertFalse(controller.isShuttingDown, "Cancelled termination must NOT permanently shut down controller")
        XCTAssertFalse(controller.isTerminationPrepared)
        XCTAssertFalse(registry.isSealed, "Cancelled termination must NOT permanently seal InFlightProcessRegistry")
        XCTAssertTrue(controller.leaseArbiter.keepAwakeClamshellLease, "Lease must stay intact after rollback")

        // Wait for rollback reconcile to re-enable Closed-Display Mode seamlessly.
        await controller.waitForIdle()
        XCTAssertTrue(controller.isSystemSleepDisabled, "ClamshellGuard must re-engage normally after cancelled quit")
        XCTAssertEqual(pmsetCalls, [true, true])
    }

    // MARK: - R4-7: DDC holdSync Outlives Acquire Timeout Until Explicit Release

    func testR4_7_DDCHoldSyncStaysParkedPastAcquireTimeoutUntilExplicitRelease() throws {
        let pool = DDCOperationQueuePool()
        let q = pool.queue(for: 42)
        // Warm queue so it exists before holdSync.
        let warmed = expectation(description: "queue warmed")
        q.async { warmed.fulfill() }
        wait(for: [warmed], timeout: 1.0)

        let release = try XCTUnwrap(pool.holdSync(acquireTimeout: 0.15))
        let ran = OSAllocatedUnfairLock(initialState: false)
        let completed = expectation(description: "queued DDC op completes after explicit release")
        q.async {
            ran.withLock { $0 = true }
            completed.fulfill()
        }

        // Sleep MORE than 2x acquireTimeout (0.35s > 0.15s): queue MUST remain parked!
        Thread.sleep(forTimeInterval: 0.35)
        XCTAssertFalse(
            ran.withLock { $0 },
            "DDC holdSync MUST NOT auto-expire at acquireTimeout; must stay held until explicit release()"
        )

        release()
        wait(for: [completed], timeout: 1.0)
        XCTAssertTrue(ran.withLock { $0 })
    }
}
