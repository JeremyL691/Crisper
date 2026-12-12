import Combine
import CoreGraphics
import Darwin
import Foundation
import XCTest

final class AuditR3RegressionTests: XCTestCase {

    // MARK: - R3-1: Durable Marker Hard Gate & Independent Lock-Holding Child Process

    @MainActor
    func testR3_1_MarkerPersistenceFailureAbortsOnAndReportsError() async {
        // Real SleepDisableMarkerStore fails cleanly when directory cannot be created (path is a file).
        let blockingFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("crisper-r3-marker-block-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: blockingFile.path, contents: Data("x".utf8))
        defer { try? FileManager.default.removeItem(at: blockingFile) }
        let brokenStore = SleepDisableMarkerStore(directory: blockingFile)
        XCTAssertFalse(brokenStore.markEnabled(), "markEnabled() must return false when directory creation fails")

        var pmsetCalls: [Bool] = []
        let controller = ClamshellSleepController(
            dependencies: .init(
                readManagedFlag: { false },
                writeManagedFlag: { _ in false },
                setSelector12: { _ in true },
                armCrashGuard: { _ in true },
                disarmCrashGuard: {},
                preserveCrashGuardForExit: {},
                isCrashGuardArmed: { true },
                canCrashGuardResetSelector12: { true },
                executePmset: { disable, _, _ in
                    pmsetCalls.append(disable)
                    return .success(())
                },
                executePmsetSync: { _, _ in true },
                readSystemSleepDisabled: { _ in false },
                readSystemSleepDisabledSync: { _ in false },
                drainInFlightPmsetSync: { _ in }
            )
        )

        controller.setKeepAwakeLease(true, promptIfNeeded: false)
        await controller.waitForIdle()

        XCTAssertTrue(pmsetCalls.isEmpty, "Must abort pmset ON when durable marker persistence fails")
        XCTAssertFalse(controller.isSystemSleepDisabled)
        XCTAssertEqual(
            controller.lastClosedDisplayError,
            ClamshellPmsetError.markerPersistenceFailed.userFacingMessage
        )
    }

    func testR3_1_IndependentLockHoldingChildSerializesCrashGuardEOFAndRejectsUnlockedWrite() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("crisper-r3-lock-exec-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let lockPath = dir.appendingPathComponent("pmset-sleep.lock").path
        let logURL = dir.appendingPathComponent("events.log")

        // Validate allowlist & abort-on-stdin-EOF before spawning.
        let rejected = PmsetExecEngine.run(
            config: .init(lockPath: lockPath, arguments: ["-a", "lowpowermode", "1"]),
            runCommand: { _, _ in XCTFail("Disallowed args must never spawn"); return 0 },
            readPmsetOutput: { _ in nil }
        )
        XCTAssertEqual(rejected.exitCode, 64)
        XCTAssertTrue(rejected.abortedBeforeSpawn)

        let eofAborted = PmsetExecEngine.run(
            config: .init(lockPath: lockPath, arguments: ["-a", "disablesleep", "1"], abortOnStdinEOF: true),
            isStdinEOF: { true },
            runCommand: { _, _ in XCTFail("Parent EOF must abort ON before spawn"); return 0 },
            readPmsetOutput: { _ in nil }
        )
        XCTAssertTrue(eofAborted.abortedBeforeSpawn)

        // Run PmsetExecEngine holding flock via posix_spawn + waitpid (NOT execv) for ~250ms,
        // while CrashGuardRecoveryEngine wakes up concurrently and waits for the lock to release.
        let onAcquired = DispatchSemaphore(value: 0)
        let onTask = Task.detached {
            PmsetExecEngine.run(
                config: .init(lockPath: lockPath, arguments: ["-a", "disablesleep", "1"], lockTimeout: 2.0),
                runCommand: { _, timeout in
                    onAcquired.signal()
                    let res = PowerGuardProcess.spawnAndWait(
                        executablePath: "/bin/sh",
                        arguments: ["-c", "sleep 0.25; printf 'ON_DONE\\n' >> '\(logURL.path)'"],
                        timeout: timeout,
                        captureStdout: false,
                        inheritStderr: false
                    )
                    return res.exitCode
                },
                readPmsetOutput: { timeout in
                    let res = PowerGuardProcess.spawnAndWait(
                        executablePath: "/bin/sh",
                        arguments: ["-c", "printf 'READBACK_DONE\\n' >> '\(logURL.path)'; printf 'SleepDisabled 1\\n'"],
                        timeout: timeout,
                        captureStdout: true,
                        inheritStderr: false
                    )
                    return res.stdout
                }
            )
        }

        XCTAssertEqual(onAcquired.wait(timeout: .now() + 2.0), .success)

        let offTask = Task.detached {
            CrashGuardRecoveryEngine.runEOFRecovery(
                config: .init(lockPath: lockPath, resetPmset: true, lockAttempts: 2, lockWindowSeconds: 2.0),
                clearSelector12: { true },
                runPmsetOff: {
                    PowerGuardProcess.spawnAndWait(
                        executablePath: "/bin/sh",
                        arguments: ["-c", "printf 'OFF_DONE\\n' >> '\(logURL.path)'"],
                        timeout: 2.0,
                        captureStdout: false,
                        inheritStderr: false
                    ).exitCode
                },
                readSleepDisabled: { false }
            )
        }

        let onOutcome = await onTask.value
        let recoveryResult = await offTask.value
        XCTAssertEqual(onOutcome.exitCode, 0)
        XCTAssertEqual(
            PowerGuardCommands.parseSleepDisabled(String(data: onOutcome.readbackStdout, encoding: .utf8) ?? ""),
            true
        )
        XCTAssertEqual(recoveryResult, .init(lockAcquired: true, selector12Cleared: true, pmsetResetConfirmed: true))

        let lines = try String(contentsOf: logURL, encoding: .utf8)
            .split(whereSeparator: \.isNewline)
            .map(String.init)
        XCTAssertEqual(
            lines,
            ["ON_DONE", "READBACK_DONE", "OFF_DONE"],
            "CrashGuard EOF OFF must wait until independent ON helper finishes write + readback and releases flock"
        )

        // When lock remains held across all retry windows, CrashGuard MUST NOT run unlocked OFF.
        let heldFD = PowerGuardLock.acquire(path: lockPath, timeout: 1.0)
        XCTAssertGreaterThanOrEqual(heldFD, 0)
        defer { PowerGuardLock.release(heldFD) }

        var unlockedOffCalled = false
        let failedRecovery = CrashGuardRecoveryEngine.runEOFRecovery(
            config: .init(
                lockPath: lockPath,
                resetPmset: true,
                lockAttempts: 2,
                lockWindowSeconds: 0.06,
                retryPauseMicroseconds: 10_000
            ),
            clearSelector12: { true },
            runPmsetOff: { unlockedOffCalled = true; return 0 },
            readSleepDisabled: { false }
        )
        XCTAssertFalse(failedRecovery.lockAcquired)
        XCTAssertFalse(failedRecovery.pmsetResetConfirmed)
        XCTAssertFalse(unlockedOffCalled, "CrashGuard MUST NEVER write pmset OFF without holding flock")
    }

    // MARK: - R3-2: Atomic onEpoch Verification After Lock Wait & Before Process.run()

    @MainActor
    func testR3_2_StaleOnEpochAfterLockWaitPreventsQueuedOnFromLaunching() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("crisper-r3-epoch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let lockPath = dir.appendingPathComponent("pmset-sleep.lock").path
        let markerURL = dir.appendingPathComponent("stale-on-launched")
        let registry = InFlightProcessRegistry()

        // Wire a real ClamshellSleepController to the shared registry so WillSleep invalidates onEpoch.
        let controller = ClamshellSleepController(
            dependencies: .init(
                readManagedFlag: { false },
                writeManagedFlag: { _ in true },
                setSelector12: { _ in true },
                armCrashGuard: { _ in true },
                disarmCrashGuard: {},
                preserveCrashGuardForExit: {},
                isCrashGuardArmed: { true },
                canCrashGuardResetSelector12: { true },
                executePmset: { _, _, _ in .success(()) },
                executePmsetSync: { _, _ in true },
                readSystemSleepDisabled: { _ in false },
                readSystemSleepDisabledSync: { _ in false },
                drainInFlightPmsetSync: { _ in }
            ),
            onLaunchRegistry: registry
        )

        registry.setCanStartOn(true)
        let capturedEpoch = try XCTUnwrap(registry.captureOnEpochIfEligible())

        // Hold flock so the queued ON subprocess passes pre-check (reserveSlot) and waits in background.
        let heldFD = PowerGuardLock.acquire(path: lockPath, timeout: 1.0)
        XCTAssertGreaterThanOrEqual(heldFD, 0)

        let queuedOnTask = Task {
            await SubprocessRunner.run(
                SubprocessRequest(
                    executablePath: "/usr/bin/touch",
                    arguments: [markerURL.path],
                    timeout: 3.0,
                    captureOutput: false,
                    exclusiveLockPath: lockPath,
                    exclusiveLockTimeout: 3.0
                ),
                registry: registry,
                abortOnShutdown: true,
                expectedOnEpoch: capturedEpoch
            )
        }

        // Wait until the background task is actively reserved and waiting on flock.
        let waitDeadline = Date().addingTimeInterval(1.0)
        while registry.activeCount == 0 && Date() < waitDeadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(registry.activeCount, 1)

        // WillSleep arrives while the queued ON is waiting on flock -> invalidates onEpoch.
        controller.handleSystemWillSleep()
        XCTAssertNotEqual(registry.currentOnEpoch, capturedEpoch)
        XCTAssertFalse(registry.canStartOn)

        // Release flock: the queued ON MUST abort atomically and NEVER spawn `/usr/bin/touch`.
        PowerGuardLock.release(heldFD)

        let output = await queuedOnTask.value
        XCTAssertTrue(output.cancelled, "Stale-epoch ON must abort after lock wait")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: markerURL.path),
            "Queued ON with invalidated epoch MUST NOT launch after lock release"
        )
    }

    // MARK: - R3-3: Missing crisperctl / Missing READY Refuses Arm & Global Disable

    @MainActor
    func testR3_3_MissingCrisperctlOrMissingReadyHandshakeRefusesArmAndGlobalSleepDisable() async {
        // Missing bundled crisperctl: NO unhandshaked /bin/sh fallback.
        let missingGuard = SleepDisableCrashGuard.makeBundled(helperPath: nil)
        XCTAssertFalse(missingGuard.canResetSelector12)
        XCTAssertTrue(missingGuard.requiresReadyHandshake)
        XCTAssertFalse(missingGuard.arm(scope: .selector12Only))
        XCTAssertFalse(missingGuard.arm(scope: .selector12AndPmset))
        XCTAssertFalse(missingGuard.isArmed)

        // Watchdog that exits non-zero before emitting READY (simulating failed IOPMrootDomain open).
        let failingReadyGuard = SleepDisableCrashGuard(
            canResetSelector12: true,
            requiresReadyHandshake: true,
            readyTimeoutSeconds: 0.3
        ) { _ in ("/bin/sh", ["-c", "exit 1"]) }
        defer { failingReadyGuard.disarm() }
        XCTAssertFalse(failingReadyGuard.arm(scope: .selector12AndPmset))
        XCTAssertFalse(failingReadyGuard.isArmed)

        // ClamshellSleepController backed by missingGuard refuses BOTH Selector 12 and pmset ON.
        var selector12Calls: [Bool] = []
        var pmsetCalls: [Bool] = []
        let controller = ClamshellSleepController(
            dependencies: .init(
                readManagedFlag: { false },
                writeManagedFlag: { _ in true },
                setSelector12: { selector12Calls.append($0); return true },
                armCrashGuard: { scope in missingGuard.arm(scope: scope) },
                disarmCrashGuard: { missingGuard.disarm() },
                preserveCrashGuardForExit: { missingGuard.preserveArmedForProcessExit() },
                isCrashGuardArmed: { missingGuard.isArmed },
                canCrashGuardResetSelector12: { missingGuard.canResetSelector12 },
                executePmset: { disable, _, _ in pmsetCalls.append(disable); return .success(()) },
                executePmsetSync: { _, _ in true },
                readSystemSleepDisabled: { _ in false },
                readSystemSleepDisabledSync: { _ in false },
                drainInFlightPmsetSync: { _ in }
            )
        )

        controller.setKeepAwakeLease(true, promptIfNeeded: false)
        await controller.waitForIdle()

        XCTAssertTrue(selector12Calls.isEmpty)
        XCTAssertTrue(pmsetCalls.isEmpty)
        XCTAssertFalse(controller.clamshellSleepDisabled)
        XCTAssertFalse(controller.isSystemSleepDisabled)
        XCTAssertEqual(
            controller.lastClosedDisplayError,
            ClamshellPmsetError.crashGuardUnavailable.userFacingMessage
        )
    }

    // MARK: - R3-4: Smart Dummy Teardown Hold Gate & Soft Reconnect Stale startID Refusal

    func testR3_4_SmartDummyHoldBlocksBatteryUnplugAndToggleOffUntilReleaseAndRefusesStaleStartID() {
        var gate = SmartDummyTeardownGate()
        gate.acquireHold()
        XCTAssertTrue(gate.isHeld)

        // Unplugging AC -> .suspendedOnBattery must NOT destroy Smart Dummy while hold > 0.
        let batteryDecision = SmartVirtualDisplayPolicy.evaluate(
            config: SmartVirtualDisplayConfig(isEnabled: true),
            input: SmartVirtualDisplayInput(powerSource: .battery, isClamshellClosed: true)
        )
        XCTAssertEqual(batteryDecision.phase, .suspendedOnBattery)
        XCTAssertFalse(gate.canDestroy(), "Battery unplug must defer Smart Dummy teardown while hold > 0")
        XCTAssertTrue(gate.deferredTeardownPending)

        // Manually toggling Smart Dummy off -> .disabled must also defer teardown while hold > 0.
        let disabledDecision = SmartVirtualDisplayPolicy.evaluate(
            config: SmartVirtualDisplayConfig(isEnabled: false),
            input: SmartVirtualDisplayInput(powerSource: .ac, isClamshellClosed: true)
        )
        XCTAssertEqual(disabledDecision.phase, .disabled)
        XCTAssertFalse(gate.canDestroy(), "Manual toggle off must defer Smart Dummy teardown while hold > 0")

        // Nested hold keeps teardown blocked until ALL holds release.
        gate.acquireHold()
        XCTAssertFalse(gate.releaseHold())
        XCTAssertFalse(gate.canDestroy())

        // Final release drops holdCount to 0 and signals immediate re-evaluation/cleanup.
        XCTAssertTrue(gate.releaseHold())
        XCTAssertFalse(gate.isHeld)
        XCTAssertTrue(gate.canDestroy(), "Once hold drops to 0, Smart Dummy teardown is permitted")

        // Soft reconnect re-enable resolution MUST return nil (never stale startID) on UUID mismatch,
        // online reassignment, or missing display.
        let mismatched = PhysicalDisplayReconnectPolicy.resolveStrandedSoftReconnectID(
            markedUUID: "UUID-TARGET",
            savedDisplayID: 3,
            enumerated: [.init(id: 3, cgUUID: "UUID-DIFFERENT-MONITOR")],
            onlineIDs: []
        )
        XCTAssertNil(mismatched, "UUID mismatch on savedDisplayID must return nil, never stale startID")

        let reassignedOnline = PhysicalDisplayReconnectPolicy.resolveStrandedSoftReconnectID(
            markedUUID: "UUID-TARGET",
            savedDisplayID: 3,
            enumerated: [.init(id: 3, cgUUID: nil)],
            onlineIDs: [3]
        )
        XCTAssertNil(reassignedOnline, "Online display reusing startID must return nil")

        let unplugged = PhysicalDisplayReconnectPolicy.resolveStrandedSoftReconnectID(
            markedUUID: "UUID-TARGET",
            savedDisplayID: 3,
            enumerated: [.init(id: 1, cgUUID: "UUID-BUILTIN")],
            onlineIDs: [1]
        )
        XCTAssertNil(unplugged, "Unplugged target missing from enumeration must return nil")
    }

    // MARK: - R3-5: Real @Published Persistence Store Saves Fresh Snapshot & Survives Restart

    @MainActor
    func testR3_5_RealPersistenceStoreCapturesFreshPendingSnapshotSurvivesRestartAndClearsOnSuccess() throws {
        struct StoredDisconnectedRecord: Codable, Equatable {
            let uuid: String
            let name: String
            let returnInput: UInt16?
        }

        @MainActor
        final class PublishedStorageHarness: ObservableObject {
            @Published var disconnected: [StoredDisconnectedRecord]
            @Published var pendingInputRestores: [PhysicalDisplayReconnectPolicy.PendingInputRestore] = []
            var inputRestoreInFlight: Set<String> = []
            let store: PhysicalDisplayReconnectPolicy.PersistenceStore

            init(store: PhysicalDisplayReconnectPolicy.PersistenceStore, initialDisconnected: [StoredDisconnectedRecord]) {
                self.store = store
                self.disconnected = initialDisconnected
                _ = store.saveSnapshot(pending: [], disconnected: initialDisconnected)
            }

            func beginReconnectInputRestore(uuid: String, name: String, returnInput: UInt16) {
                let updated = PhysicalDisplayReconnectPolicy.applyReconnectInputRestoreStart(
                    uuid: uuid,
                    name: name,
                    returnInput: returnInput,
                    currentPending: pendingInputRestores,
                    currentInFlight: inputRestoreInFlight,
                    currentDisconnected: disconnected,
                    recordUUID: \.uuid,
                    persistTransition: { pendingSnapshot, disconnectedSnapshot in
                        self.store.persistReconnectTransition(
                            pending: pendingSnapshot,
                            disconnected: disconnectedSnapshot
                        )
                    }
                )
                XCTAssertTrue(updated.saved)
                pendingInputRestores = updated.pending
                inputRestoreInFlight = updated.inFlight
                disconnected = updated.disconnected
            }

            func finishReconnectInputRestore(uuid: String, succeeded: Bool) {
                let finished = PhysicalDisplayReconnectPolicy.applyInputRestoreFinish(
                    uuid: uuid,
                    succeeded: succeeded,
                    currentPending: pendingInputRestores,
                    currentInFlight: inputRestoreInFlight,
                    savePending: { snapshot in
                        self.store.saveSnapshot(pending: snapshot, disconnected: self.disconnected)
                    }
                )
                XCTAssertTrue(finished.saved)
                pendingInputRestores = finished.pending
                inputRestoreInFlight = finished.inFlight
            }
        }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("crisper-r3-5-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let stateFileURL = dir.appendingPathComponent("display-reconnect-state.json")

        let suiteName = "com.crisper.tests.r3-5.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = PhysicalDisplayReconnectPolicy.PersistenceStore(
            stateFileURL: stateFileURL,
            userDefaults: defaults,
            desiredKey: "test.desired",
            pendingInputRestoresKey: "test.pending"
        )
        let harness = PublishedStorageHarness(
            store: store,
            initialDisconnected: [StoredDisconnectedRecord(uuid: "UUID-EXT", name: "Studio Display", returnInput: 0x0F)]
        )

        // (a) Immediately on reconnect start, persistence store MUST contain the fresh pending snapshot
        //     and have dropped the disconnected record (no Swift `inout` stale write-back bug).
        harness.beginReconnectInputRestore(uuid: "UUID-EXT", name: "Studio Display", returnInput: 0x0F)
        XCTAssertEqual(harness.pendingInputRestores.map(\.uuid), ["UUID-EXT"])
        XCTAssertTrue(harness.disconnected.isEmpty)

        // (b) Simulate app restart by instantiating a brand-new PersistenceStore over the same state file.
        let restartedAfterStart = PhysicalDisplayReconnectPolicy.PersistenceStore(
            stateFileURL: stateFileURL,
            userDefaults: defaults,
            desiredKey: "test.desired",
            pendingInputRestoresKey: "test.pending"
        )
        XCTAssertEqual(
            restartedAfterStart.loadPending(),
            [.init(uuid: "UUID-EXT", name: "Studio Display", returnInput: 0x0F)],
            "Restart reload immediately after reconnect start must recover pendingInputRestore"
        )
        XCTAssertTrue(restartedAfterStart.loadDisconnected(as: [StoredDisconnectedRecord].self).isEmpty)

        // Failed DDC write keeps the persisted pending snapshot intact across restart.
        harness.finishReconnectInputRestore(uuid: "UUID-EXT", succeeded: false)
        XCTAssertEqual(
            restartedAfterStart.loadPending(),
            [.init(uuid: "UUID-EXT", name: "Studio Display", returnInput: 0x0F)]
        )

        // (c) Successful DDC write IMMEDIATELY clears persisted pending snapshot; restart reload sees empty.
        harness.finishReconnectInputRestore(uuid: "UUID-EXT", succeeded: true)
        XCTAssertTrue(harness.pendingInputRestores.isEmpty)
        let restartedAfterSuccess = PhysicalDisplayReconnectPolicy.PersistenceStore(
            stateFileURL: stateFileURL,
            userDefaults: defaults,
            desiredKey: "test.desired",
            pendingInputRestoresKey: "test.pending"
        )
        XCTAssertTrue(
            restartedAfterSuccess.loadPending().isEmpty,
            "Restart reload after successful DDC restore must NOT retain stale pendingInputRestore"
        )
    }

    // MARK: - R3-6: applicationShouldTerminate Pre-Quit Rescue, Live UUID Online Verification & Cancel

    func testR3_6_ApplicationShouldTerminateVerifiesLiveUUIDAndCancelsQuitToPreserveSmartDummy() {
        // Case 1: Sleep recovery runs FIRST; physical rescue + live UUID verification succeeds -> .terminateNow.
        var order: [String] = []
        var alertShown = false
        let okDecision = AppShouldTerminateCoordinator.evaluate(
            shutdownKeepAwake: { order.append("keepAwake") },
            shutdownClamshellGuard: { order.append("clamshellGuard") },
            needsPhysicalRescue: { order.append("checkRescue"); return true },
            rescuePhysicalDisplayAndVerifyOnline: {
                PhysicalDisplayQuitRescuePolicy.executeAndVerifyOnline(
                    acquireDDCHold: { order.append("ddcHold"); return { order.append("ddcRelease") } },
                    commitEnable: { order.append("commitEnable"); return "UUID-PHYS-1" },
                    verifyUUIDOnline: { uuid in
                        order.append("verifyOnline:\(uuid)")
                        return uuid == "UUID-PHYS-1"
                    }
                )
            },
            onRescueFailed: { alertShown = true }
        )
        XCTAssertEqual(okDecision, .terminateNow)
        XCTAssertFalse(alertShown)
        XCTAssertEqual(
            order,
            ["keepAwake", "clamshellGuard", "checkRescue", "ddcHold", "commitEnable", "ddcRelease", "verifyOnline:UUID-PHYS-1"]
        )

        // Case 2: DDC hold times out -> sleep still recovered first, commit refused, quit cancelled.
        var ddcOrder: [String] = []
        var ddcCommitCalled = false
        var ddcAlertShown = false
        let ddcFailDecision = AppShouldTerminateCoordinator.evaluate(
            shutdownKeepAwake: { ddcOrder.append("keepAwake") },
            shutdownClamshellGuard: { ddcOrder.append("clamshellGuard") },
            needsPhysicalRescue: { true },
            rescuePhysicalDisplayAndVerifyOnline: {
                PhysicalDisplayQuitRescuePolicy.executeAndVerifyOnline(
                    acquireDDCHold: { nil },
                    commitEnable: { ddcCommitCalled = true; return "UUID-PHYS-1" },
                    verifyUUIDOnline: { _ in true }
                )
            },
            onRescueFailed: { ddcAlertShown = true }
        )
        XCTAssertEqual(ddcFailDecision, .terminateCancel)
        XCTAssertFalse(ddcCommitCalled)
        XCTAssertTrue(ddcAlertShown)
        XCTAssertEqual(ddcOrder, ["keepAwake", "clamshellGuard"])

        // Case 3: CGCompleteDisplayConfiguration returns success (e.g. sleep transition), but live
        // CoreGraphics UUID verification reports display still offline -> quit cancelled to keep Smart Dummy.
        var unverifiedAlertShown = false
        let unverifiedDecision = AppShouldTerminateCoordinator.evaluate(
            shutdownKeepAwake: {},
            shutdownClamshellGuard: {},
            needsPhysicalRescue: { true },
            rescuePhysicalDisplayAndVerifyOnline: {
                PhysicalDisplayQuitRescuePolicy.executeAndVerifyOnline(
                    acquireDDCHold: { {} },
                    commitEnable: { "UUID-PHYS-1" },
                    verifyUUIDOnline: { _ in false }
                )
            },
            onRescueFailed: { unverifiedAlertShown = true }
        )
        XCTAssertEqual(unverifiedDecision, .terminateCancel)
        XCTAssertTrue(unverifiedAlertShown)
    }
}
