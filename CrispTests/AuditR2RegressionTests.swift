import CoreGraphics
import Darwin
import Foundation
import XCTest

final class AuditR2RegressionTests: XCTestCase {

    // MARK: - R2-1: Pre-Launch Seal Gate, Sync Atomic Marker File & Cross-Process Flock

    func testR2_1_SealedRegistryRejectsQueuedOnBeforeProcessRun() async {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("crisper-r2-seal-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let markerURL = dir.appendingPathComponent("stale-on-ran")
        let registry = InFlightProcessRegistry()

        // Simulate a slot reserved just before shutdown seals: seal must wait for the slot to drain.
        let pendingSlot = try? XCTUnwrap(registry.reserveSlot(abortOnShutdown: true))
        XCTAssertNotNil(pendingSlot)
        XCTAssertEqual(registry.activeCount, 1)

        let drained = expectation(description: "sealAndDrain waits for pre-launch reserved slot")
        DispatchQueue.global().async {
            registry.sealAndDrainOrAbortSync(timeout: 1.5)
            drained.fulfill()
        }

        // Wait until seal flag flips while slot is still held.
        let sealDeadline = Date().addingTimeInterval(1.0)
        while !registry.isSealed && Date() < sealDeadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(registry.isSealed)
        if let pendingSlot {
            XCTAssertFalse(registry.canLaunch(slotID: pendingSlot), "Reserved slot must see seal before Process.run()")
            registry.releaseSlot(pendingSlot)
        }
        await fulfillment(of: [drained], timeout: 2.0)

        // Any new ON attempt submitted after seal is rejected immediately without spawning a process.
        let output = await SubprocessRunner.run(
            SubprocessRequest(
                executablePath: "/usr/bin/touch",
                arguments: [markerURL.path],
                timeout: 2.0,
                captureOutput: false
            ),
            registry: registry,
            abortOnShutdown: true
        )
        XCTAssertTrue(output.cancelled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: markerURL.path))
    }

    func testR2_1_SyncAtomicMarkerFileAndCrossProcessFlockSerialization() async {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("crisper-r2-flock-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = SleepDisableMarkerStore(directory: dir)
        XCTAssertFalse(store.markerExists())
        XCTAssertTrue(store.writeMarkerSync())
        XCTAssertTrue(store.markerExists())
        store.removeMarkerSync()
        XCTAssertFalse(store.markerExists())

        // Hold an exclusive flock on store.lockURL while launching a locked subprocess;
        // verify it waits until we release the flock and only then executes.
        let lockFD = SubprocessRunner.acquireFileLock(path: store.lockURL.path, timeout: 1.0)
        XCTAssertGreaterThanOrEqual(lockFD, 0)
        let ranMarker = dir.appendingPathComponent("locked-step-finished")

        let task = Task {
            await SubprocessRunner.run(
                SubprocessRequest(
                    executablePath: "/usr/bin/touch",
                    arguments: [ranMarker.path],
                    timeout: 3.0,
                    captureOutput: false,
                    exclusiveLockPath: store.lockURL.path,
                    exclusiveLockTimeout: 3.0
                )
            )
        }

        try? await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: ranMarker.path),
            "Locked subprocess must wait while another holder owns flock(LOCK_EX)"
        )

        _ = flock(lockFD, LOCK_UN)
        Darwin.close(lockFD)

        let output = await task.value
        XCTAssertTrue(output.succeeded)
        XCTAssertTrue(FileManager.default.fileExists(atPath: ranMarker.path))
    }

    // MARK: - R2-2: WillSleep During Authorization Prompt & Mid-ON Compensating OFF

    @MainActor
    func testR2_2_WillSleepDuringAuthPromptBlocksOnAndSelector12() async {
        var authStarted: CheckedContinuation<Void, Never>?
        var finishAuth: CheckedContinuation<Result<Void, ClamshellPmsetError>, Never>?
        var pmsetCalls: [Bool] = []
        var selector12Calls: [Bool] = []
        var managedFlag = false

        let controller = ClamshellSleepController(
            dependencies: .init(
                readManagedFlag: { managedFlag },
                writeManagedFlag: { managedFlag = $0; return true },
                setSelector12: { selector12Calls.append($0); return true },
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
                drainInFlightPmsetSync: { _ in },
                isAuthorized: { false },
                requestAuthorization: {
                    authStarted?.resume()
                    authStarted = nil
                    return await withCheckedContinuation { cont in
                        finishAuth = cont
                    }
                }
            )
        )

        let waitForAuth = Task { @MainActor in
            await withCheckedContinuation { cont in
                authStarted = cont
                controller.setKeepAwakeLease(true, promptIfNeeded: true)
            }
        }
        await waitForAuth.value

        // System enters sleep while the administrator authorization sheet is still open.
        controller.handleSystemWillSleep()
        let selector12CountBeforeAuthReturn = selector12Calls.count

        // Authorization succeeds after WillSleep arrived.
        finishAuth?.resume(returning: .success(()))
        finishAuth = nil
        await controller.waitForIdle()

        XCTAssertTrue(pmsetCalls.isEmpty, "Must NOT launch pmset ON after WillSleep arrived during auth")
        XCTAssertFalse(managedFlag)
        XCTAssertFalse(controller.clamshellSleepDisabled)
        let selector12AfterAuth = Array(selector12Calls.dropFirst(selector12CountBeforeAuthReturn))
        XCTAssertFalse(selector12AfterAuth.contains(true), "Must NOT assert Selector 12 after WillSleep")
    }

    @MainActor
    func testR2_2_WillSleepMidOnSkipsSelector12AndRunsCompensatingOffWithReadback() async {
        var onStarted: CheckedContinuation<Void, Never>?
        var releaseOn: CheckedContinuation<Void, Never>?
        var pmsetCalls: [Bool] = []
        var selector12Calls: [Bool] = []
        var liveSleepDisabled: Bool? = false
        var managedFlag = false

        let controller = ClamshellSleepController(
            dependencies: .init(
                readManagedFlag: { managedFlag },
                writeManagedFlag: { managedFlag = $0; return true },
                setSelector12: { selector12Calls.append($0); return true },
                armCrashGuard: { _ in true },
                disarmCrashGuard: {},
                preserveCrashGuardForExit: {},
                isCrashGuardArmed: { true },
                canCrashGuardResetSelector12: { true },
                executePmset: { disable, _, _ in
                    pmsetCalls.append(disable)
                    if disable {
                        onStarted?.resume()
                        onStarted = nil
                        await withCheckedContinuation { cont in
                            releaseOn = cont
                        }
                        liveSleepDisabled = true
                    } else {
                        liveSleepDisabled = false
                    }
                    return .success(())
                },
                executePmsetSync: { _, _ in true },
                readSystemSleepDisabled: { _ in liveSleepDisabled },
                readSystemSleepDisabledSync: { _ in liveSleepDisabled },
                drainInFlightPmsetSync: { _ in }
            )
        )

        let started = Task { @MainActor in
            await withCheckedContinuation { cont in
                onStarted = cont
                controller.setKeepAwakeLease(true, promptIfNeeded: false)
            }
        }
        await started.value

        // WillSleep arrives while pmset ON is already in flight.
        controller.handleSystemWillSleep()
        let selectorCountAtSleep = selector12Calls.count
        releaseOn?.resume()
        releaseOn = nil
        await controller.waitForIdle()

        XCTAssertEqual(pmsetCalls, [true, false], "Mid-ON WillSleep must trigger compensating pmset OFF")
        XCTAssertEqual(liveSleepDisabled, false)
        XCTAssertFalse(controller.isSystemSleepDisabled)
        XCTAssertFalse(managedFlag)
        XCTAssertFalse(controller.clamshellSleepDisabled)
        let selector12AfterSleep = Array(selector12Calls.dropFirst(selectorCountAtSleep))
        XCTAssertFalse(selector12AfterSleep.contains(true), "Must NOT re-assert Selector 12 after WillSleep")
    }

    // MARK: - R2-3: CrashGuard READY Handshake & Preserving Surviving Guard on Kernel Clear Failure

    func testR2_3_CrashGuardRequiresReadyHandshakeAndPreservesOldGuardOnFailure() {
        var failUpgrade = false
        let guardProc = SleepDisableCrashGuard(
            canResetSelector12: true,
            requiresReadyHandshake: true,
            readyTimeoutSeconds: 0.25
        ) { scope in
            if scope == .selector12AndPmset && failUpgrade {
                // Never prints READY\n -> handshake MUST time out and fail.
                return ("/bin/sleep", ["5"])
            }
            let script = "trap 'exit 0' TERM INT; printf 'READY\\n'; while IFS= read -r l || [ -n \"$l\" ]; do :; done"
            return ("/bin/sh", ["-c", script])
        }
        defer { guardProc.disarm() }

        XCTAssertTrue(guardProc.arm(scope: .selector12Only))
        let originalPID = guardProc.childPID
        XCTAssertNotNil(originalPID)
        XCTAssertEqual(guardProc.armedScope, .selector12Only)

        failUpgrade = true
        XCTAssertFalse(
            guardProc.arm(scope: .selector12AndPmset),
            "Watchdog that fails to emit READY\\n must be rejected"
        )
        XCTAssertTrue(guardProc.isArmed, "Previous live CrashGuard must remain armed when upgrade handshake fails")
        XCTAssertEqual(guardProc.childPID, originalPID)
        XCTAssertEqual(guardProc.armedScope, .selector12Only)
    }

    @MainActor
    func testR2_3_FailedSelector12ClearKeepsOldGuardArmedAndPreservesTrackingOnFailedReinforce() async {
        var armed = false
        var disarmCount = 0
        var allowSelector12Clear = false
        var allowSelector12Enable = true
        var allowSelector12OnlyGuard = true

        let controller = ClamshellSleepController(
            dependencies: .init(
                readManagedFlag: { false },
                writeManagedFlag: { _ in true },
                setSelector12: { disableSleep in
                    disableSleep ? allowSelector12Enable : allowSelector12Clear
                },
                armCrashGuard: { scope in
                    if scope == .selector12Only && !allowSelector12OnlyGuard {
                        return false
                    }
                    armed = true
                    return true
                },
                disarmCrashGuard: { disarmCount += 1; armed = false },
                preserveCrashGuardForExit: {},
                isCrashGuardArmed: { armed },
                canCrashGuardResetSelector12: { true },
                executePmset: { _, _, _ in .failure(.notAuthorized) },
                executePmsetSync: { _, _ in false },
                readSystemSleepDisabled: { _ in false },
                readSystemSleepDisabledSync: { _ in false },
                drainInFlightPmsetSync: { _ in }
            )
        )

        // First engage Selector 12 cleanly; then fail downgrade to .selector12Only AND fail Selector 12 clear.
        allowSelector12OnlyGuard = true
        controller.setKeepAwakeLease(true, promptIfNeeded: false)
        XCTAssertTrue(controller.clamshellSleepDisabled)

        allowSelector12OnlyGuard = false
        allowSelector12Clear = false
        await controller.waitForIdle()

        XCTAssertTrue(controller.clamshellSleepDisabled, "Failed Selector 12 clear must preserve tracked state as true")
        XCTAssertTrue(armed, "Surviving CrashGuard MUST NOT be disarmed when Selector 12 clear fails")
        XCTAssertEqual(disarmCount, 0)

        // Re-asserting Selector 12 while already true must NOT falsely flip clamshellSleepDisabled to false on failure.
        allowSelector12Enable = false
        XCTAssertFalse(controller.reinforceSelector12IfArmed())
        XCTAssertTrue(controller.clamshellSleepDisabled)
    }

    // MARK: - R2-4: Soft Reconnect Pre-Commit Identity & Sleep Guard Verification

    func testR2_4_SoftReconnectPreCommitRejectsUUIDMismatchAndMissingSleepGuard() {
        // Mismatched UUID on expectedDisplayID -> refuse.
        XCTAssertEqual(
            PhysicalDisplayReconnectPolicy.validateSoftReconnectPreCommit(.init(
                targetUUID: "UUID-TARGET",
                expectedDisplayID: 3,
                onlineDisplayUUIDs: [1: "UUID-BUILTIN", 3: "UUID-DIFFERENT"],
                onlinePhysicalDisplayIDs: [1, 3],
                blinkSleepGuardDisplayID: nil,
                mountedSmartDummyDisplayID: nil,
                onlineDisplayIDs: [1, 3],
                requiresSleepGuardWhenSoleDisplay: true
            )),
            .displayNotFound
        )

        // Portable sole-screen blink with online blink guard -> proceed.
        XCTAssertEqual(
            PhysicalDisplayReconnectPolicy.validateSoftReconnectPreCommit(.init(
                targetUUID: "UUID-SOLE",
                expectedDisplayID: 3,
                onlineDisplayUUIDs: [3: "UUID-SOLE", 88: "UUID-BLINK-GUARD"],
                onlinePhysicalDisplayIDs: [3],
                blinkSleepGuardDisplayID: 88,
                mountedSmartDummyDisplayID: nil,
                onlineDisplayIDs: [3, 88],
                requiresSleepGuardWhenSoleDisplay: true
            )),
            .proceed
        )

        // Portable sole-screen blink whose blink guard vanished before commit -> refuse!
        XCTAssertEqual(
            PhysicalDisplayReconnectPolicy.validateSoftReconnectPreCommit(.init(
                targetUUID: "UUID-SOLE",
                expectedDisplayID: 3,
                onlineDisplayUUIDs: [3: "UUID-SOLE"],
                onlinePhysicalDisplayIDs: [3],
                blinkSleepGuardDisplayID: 88,
                mountedSmartDummyDisplayID: nil,
                onlineDisplayIDs: [3],
                requiresSleepGuardWhenSoleDisplay: true
            )),
            .wouldLeaveNoActiveDisplay
        )
    }

    // MARK: - R2-5: Persist Pending Input Restore Before Dropping Disconnected & In-Flight Visibility

    func testR2_5_PersistsPendingBeforeDroppingDisconnectedAndTracksInFlightRestore() throws {
        var pending: [PhysicalDisplayReconnectPolicy.PendingInputRestore] = []
        var inFlight: Set<String> = []
        var persistedSnapshots: [[PhysicalDisplayReconnectPolicy.PendingInputRestore]] = []
        var order: [String] = []

        PhysicalDisplayReconnectPolicy.beginInputRestoreBeforeDroppingDisconnected(
            uuid: "UUID-EXT",
            name: "Studio Display",
            returnInput: 0x0F,
            pendingInputRestores: &pending,
            inFlightInputRestores: &inFlight,
            onPersistPending: { snapshot in
                order.append("persistPending")
                persistedSnapshots.append(snapshot)
            },
            onDropDisconnected: {
                order.append("dropDisconnected")
            }
        )

        XCTAssertEqual(order, ["persistPending", "dropDisconnected"])
        XCTAssertEqual(persistedSnapshots.first?.map(\.uuid), ["UUID-EXT"])
        XCTAssertTrue(
            PhysicalDisplayReconnectPolicy.hasIncompleteInputRestore(
                uuid: "UUID-EXT",
                pendingInputRestores: pending,
                inFlightInputRestores: inFlight
            )
        )

        // While input restore is in flight, `display connect` sees pendingInputRestore=true and
        // MUST emit a connect change rather than misreporting a no-op success.
        let inFlightDisplay = CrispControlDisplay(
            id: 4, name: "Studio Display", brightness: 50, isBuiltin: false, uuid: "UUID-EXT",
            connected: true, pendingInputRestore: true
        )
        let connectReq = try JSONEncoder().encode(
            CrispControlRequest(command: .connectDisplay, selector: "UUID-EXT")
        )
        let result = CrispControlModel.handle(connectReq, displays: [inFlightDisplay])
        XCTAssertEqual(result.connectionChange, CrispControlConnectionChange(uuid: "UUID-EXT", connect: true))

        // Failed DDC write clears in-flight flag but retains persisted pending record for retry.
        PhysicalDisplayReconnectPolicy.finishInputRestore(
            uuid: "UUID-EXT",
            succeeded: false,
            pendingInputRestores: &pending,
            inFlightInputRestores: &inFlight,
            onPersistPending: { persistedSnapshots.append($0) }
        )
        XCTAssertFalse(inFlight.contains("UUID-EXT"))
        XCTAssertEqual(pending.map(\.uuid), ["UUID-EXT"])
        XCTAssertTrue(
            PhysicalDisplayReconnectPolicy.hasIncompleteInputRestore(
                uuid: "UUID-EXT",
                pendingInputRestores: pending,
                inFlightInputRestores: inFlight
            )
        )

        // Successful DDC write clears persisted pending record.
        PhysicalDisplayReconnectPolicy.finishInputRestore(
            uuid: "UUID-EXT",
            succeeded: true,
            pendingInputRestores: &pending,
            inFlightInputRestores: &inFlight,
            onPersistPending: { persistedSnapshots.append($0) }
        )
        XCTAssertTrue(pending.isEmpty)
        XCTAssertFalse(
            PhysicalDisplayReconnectPolicy.hasIncompleteInputRestore(
                uuid: "UUID-EXT",
                pendingInputRestores: pending,
                inFlightInputRestores: inFlight
            )
        )
    }

    // MARK: - R2-6: Termination Order & Refusing Quit Commit When DDC Hold Fails

    func testR2_6_TerminationRunsSleepRecoveryBeforeMirrorsAndSkipsDummyTeardownWhenRescueFails() {
        var order: [String] = []
        let confirmed = AppTerminationSequence.run(
            shutdownKeepAwake: { order.append("keepAwake") },
            shutdownClamshellGuard: { order.append("clamshellGuard") },
            teardownMirrors: { order.append("teardownMirrors") },
            restorePhysicalDisplay: { order.append("restorePhysical"); return false },
            shutdownVirtualDisplay: { order.append("virtualDisplay") }
        )
        XCTAssertFalse(confirmed)
        XCTAssertEqual(
            order,
            ["keepAwake", "clamshellGuard", "teardownMirrors", "restorePhysical"],
            "Must finish sleep recovery before mirrors and skip Smart Dummy teardown if physical rescue failed"
        )

        // DDC hold failure MUST refuse to invoke CGCompleteDisplayConfiguration.
        var commitCalled = false
        let rescuedWhenDDCHoldFailed = PhysicalDisplayQuitRescuePolicy.execute(
            acquireDDCHold: { nil },
            commitEnable: { commitCalled = true; return true }
        )
        XCTAssertFalse(rescuedWhenDDCHoldFailed)
        XCTAssertFalse(commitCalled, "Must NEVER run CGCompleteDisplayConfiguration when DDC hold timed out")

        var releaseCalled = false
        let rescuedWhenDDCHoldSucceeded = PhysicalDisplayQuitRescuePolicy.execute(
            acquireDDCHold: { { releaseCalled = true } },
            commitEnable: { commitCalled = true; return true }
        )
        XCTAssertTrue(rescuedWhenDDCHoldSucceeded)
        XCTAssertTrue(commitCalled)
        XCTAssertTrue(releaseCalled)
    }
}
