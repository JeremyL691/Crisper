import CoreGraphics
import Darwin
import Foundation
import XCTest

final class AuditFixesRegressionTests: XCTestCase {

    // MARK: - P1-1: Mandatory SleepDisabled=0 Readback, CrashGuard Preservation & Refusing Sudoers Removal

    @MainActor
    func testP1_1_PrepareForAuthorizationRemovalFailsAndKeepsGuardWhenReadbackIsNotZero() async {
        var managedFlag = true
        var crashGuardArmed = true
        var disarmCount = 0
        var liveSleepDisabled: Bool? = true
        var selector12History: [Bool] = []

        let controller = ClamshellSleepController(
            dependencies: .init(
                readManagedFlag: { managedFlag },
                writeManagedFlag: { managedFlag = $0; return true },
                setSelector12: { selector12History.append($0); return true },
                armCrashGuard: { _ in crashGuardArmed = true; return true },
                disarmCrashGuard: { disarmCount += 1; crashGuardArmed = false },
                preserveCrashGuardForExit: {},
                isCrashGuardArmed: { crashGuardArmed },
                canCrashGuardResetSelector12: { true },
                executePmset: { _, _, _ in .success(()) },
                executePmsetSync: { _, _ in true },
                readSystemSleepDisabled: { _ in liveSleepDisabled },
                readSystemSleepDisabledSync: { _ in liveSleepDisabled },
                drainInFlightPmsetSync: { _ in }
            )
        )

        // Case 1: pmset exits 0, but readback still reports SleepDisabled == 1 -> MUST fail & keep guard.
        let res1 = await controller.prepareForAuthorizationRemoval()
        guard case .failure(.verificationFailed(liveState: true)) = res1 else {
            return XCTFail("Expected verificationFailed(liveState: true), got \(res1)")
        }
        XCTAssertTrue(managedFlag, "managedFlag must stay true when SleepDisabled=0 is unconfirmed")
        XCTAssertTrue(crashGuardArmed, "CrashGuard must remain armed when recovery is unconfirmed")
        XCTAssertEqual(disarmCount, 0)
        controller.finishAuthorizationRemoval(succeeded: false)

        // Case 2: readback times out / returns nil -> MUST still fail & keep guard.
        liveSleepDisabled = nil
        let res2 = await controller.prepareForAuthorizationRemoval()
        guard case .failure(.verificationFailed(liveState: nil)) = res2 else {
            return XCTFail("Expected verificationFailed(liveState: nil), got \(res2)")
        }
        XCTAssertTrue(managedFlag)
        XCTAssertTrue(crashGuardArmed)
        XCTAssertEqual(disarmCount, 0)
        controller.finishAuthorizationRemoval(succeeded: false)

        // Case 3: readback confirms SleepDisabled == 0 -> clears managedFlag, disarms guard, succeeds.
        liveSleepDisabled = false
        let res3 = await controller.prepareForAuthorizationRemoval()
        guard case .success = res3 else {
            return XCTFail("Expected success once SleepDisabled == 0 confirmed, got \(res3)")
        }
        XCTAssertFalse(managedFlag)
        XCTAssertFalse(crashGuardArmed)
        XCTAssertEqual(disarmCount, 1)
        controller.finishAuthorizationRemoval(succeeded: true)
    }

    @MainActor
    func testP1_1_ShutdownPreservesCrashGuardAndManagedFlagOnFailedReadbackAndIsIdempotent() {
        var managedFlag = true
        var crashGuardArmed = true
        var disarmCount = 0
        var preserveCount = 0
        var syncPmsetCalls = 0
        var events: [String] = []

        let controller = ClamshellSleepController(
            dependencies: .init(
                readManagedFlag: { managedFlag },
                writeManagedFlag: { managedFlag = $0; return true },
                setSelector12: { events.append("selector12:\($0)"); return true },
                armCrashGuard: { _ in crashGuardArmed = true; return true },
                disarmCrashGuard: { disarmCount += 1; crashGuardArmed = false },
                preserveCrashGuardForExit: { preserveCount += 1; events.append("preserve") },
                isCrashGuardArmed: { crashGuardArmed },
                canCrashGuardResetSelector12: { true },
                executePmset: { _, _, _ in .success(()) },
                executePmsetSync: { disable, _ in
                    syncPmsetCalls += 1
                    events.append("pmsetSync:\(disable)")
                    return true
                },
                readSystemSleepDisabled: { _ in true },
                readSystemSleepDisabledSync: { _ in
                    events.append("readbackSync")
                    return true
                },
                drainInFlightPmsetSync: { _ in events.append("drain") }
            )
        )

        XCTAssertFalse(controller.shutdown())
        XCTAssertTrue(managedFlag, "managedFlag must NOT be cleared when shutdown cannot verify SleepDisabled=0")
        XCTAssertTrue(crashGuardArmed, "CrashGuard must stay armed for process-exit Pipe-EOF fallback")
        XCTAssertEqual(disarmCount, 0)
        XCTAssertEqual(preserveCount, 1)
        XCTAssertEqual(events, ["drain", "selector12:false", "pmsetSync:false", "readbackSync", "preserve"])

        // Second shutdown call (e.g. from VirtualDisplayService) must be a no-op and not disarm.
        XCTAssertFalse(controller.shutdown())
        XCTAssertEqual(syncPmsetCalls, 1)
        XCTAssertEqual(disarmCount, 0)
        XCTAssertTrue(crashGuardArmed)
    }

    // MARK: - P1-2: Pre-Persist Managed Flag, Serialized ON/OFF Ordering & System-Will-Sleep Barrier

    @MainActor
    func testP1_2_PrePersistsManagedFlagBeforeOnAndSerializesOffBehindInFlightOn() async {
        var managedFlag = false
        var managedFlagObservedAtOnStart = false
        var liveSleepDisabled: Bool? = false
        var writeOrder: [String] = []
        var onStartedContinuation: CheckedContinuation<Void, Never>?
        var releaseOnContinuation: CheckedContinuation<Void, Never>?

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
                executePmset: { disableSleep, _, _ in
                    if disableSleep {
                        managedFlagObservedAtOnStart = managedFlag
                        writeOrder.append("ON:start")
                        onStartedContinuation?.resume()
                        onStartedContinuation = nil
                        await withCheckedContinuation { cont in
                            releaseOnContinuation = cont
                        }
                        liveSleepDisabled = true
                        writeOrder.append("ON:end")
                    } else {
                        writeOrder.append("OFF")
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
                onStartedContinuation = cont
                controller.setKeepAwakeLease(true, promptIfNeeded: false)
            }
        }
        await started.value
        XCTAssertTrue(managedFlagObservedAtOnStart, "managedFlag must be persisted BEFORE pmset ON executes")

        // Request authorization removal while ON is mid-flight: OFF must wait behind ON, never race it.
        let removalTask = Task { @MainActor in
            await controller.prepareForAuthorizationRemoval()
        }
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(writeOrder, ["ON:start"], "OFF must wait for in-flight ON to finish")

        releaseOnContinuation?.resume()
        releaseOnContinuation = nil

        let removalResult = await removalTask.value
        guard case .success = removalResult else {
            return XCTFail("Expected serialized removal to succeed, got \(removalResult)")
        }
        XCTAssertEqual(writeOrder, ["ON:start", "ON:end", "OFF"])
        XCTAssertEqual(liveSleepDisabled, false)
        XCTAssertFalse(managedFlag)
    }

    @MainActor
    func testP1_2_SystemWillSleepPausesDriftMonitorAndBlocksNewOnUntilWake() async {
        var driftActiveHistory: [Bool] = []
        var pmsetCalls: [Bool] = []
        var liveSleepDisabled: Bool? = false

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
                executePmset: { disable, _, _ in
                    pmsetCalls.append(disable)
                    liveSleepDisabled = disable
                    return .success(())
                },
                executePmsetSync: { _, _ in true },
                readSystemSleepDisabled: { _ in liveSleepDisabled },
                readSystemSleepDisabledSync: { _ in liveSleepDisabled },
                drainInFlightPmsetSync: { _ in },
                onDriftMonitorSync: { driftActiveHistory.append($0) }
            )
        )

        controller.handleSystemWillSleep()
        XCTAssertEqual(driftActiveHistory.last, false)

        controller.setKeepAwakeLease(true, promptIfNeeded: false)
        await controller.waitForIdle()
        XCTAssertTrue(pmsetCalls.isEmpty, "Must not initiate pmset ON while system is entering sleep")
        let healedWhileSleeping = await controller.healDetectedExternalDrift()
        XCTAssertFalse(healedWhileSleeping)

        controller.handleSystemHasPoweredOn()
        await controller.waitForIdle()
        XCTAssertEqual(pmsetCalls, [true])
        XCTAssertEqual(driftActiveHistory.last, true)
    }

    // MARK: - P1-3: CrashGuard Gate Before Global State & Zero-Gap Fallback

    @MainActor
    func testP1_3_ArmFailureRefusesSelector12AndPmsetGlobalMutations() async {
        var selector12Calls: [Bool] = []
        var pmsetCalls: [Bool] = []

        let controller = ClamshellSleepController(
            dependencies: .init(
                readManagedFlag: { false },
                writeManagedFlag: { _ in true },
                setSelector12: { selector12Calls.append($0); return true },
                armCrashGuard: { _ in false },
                disarmCrashGuard: {},
                preserveCrashGuardForExit: {},
                isCrashGuardArmed: { false },
                canCrashGuardResetSelector12: { true },
                executePmset: { disable, _, _ in pmsetCalls.append(disable); return .success(()) },
                executePmsetSync: { _, _ in true },
                readSystemSleepDisabled: { _ in false },
                readSystemSleepDisabledSync: { _ in false },
                drainInFlightPmsetSync: { _ in }
            )
        )

        controller.setKeepAwakeLease(true, promptIfNeeded: false)
        await controller.waitForIdle()

        XCTAssertTrue(selector12Calls.isEmpty, "Must never write Selector 12 if CrashGuard fails to arm")
        XCTAssertTrue(pmsetCalls.isEmpty, "Must never run pmset ON if CrashGuard fails to arm")
        XCTAssertFalse(controller.clamshellSleepDisabled)
        XCTAssertFalse(controller.isSystemSleepDisabled)
        XCTAssertNotNil(controller.lastClosedDisplayError)
    }

    @MainActor
    func testP1_3_UnauthorizedFallbackKeepsSelector12GuardedOrClearsSelector12() async {
        var armedScopes: [SleepDisableCrashGuard.Scope] = []
        var armed = false
        var selector12State = false
        var managedFlag = false

        // Case A: CrashGuard supports Selector 12 reset -> downgrades to .selector12Only instead of disarming.
        let guardedController = ClamshellSleepController(
            dependencies: .init(
                readManagedFlag: { managedFlag },
                writeManagedFlag: { managedFlag = $0; return true },
                setSelector12: { selector12State = $0; return true },
                armCrashGuard: { scope in armedScopes.append(scope); armed = true; return true },
                disarmCrashGuard: { armed = false },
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

        guardedController.setKeepAwakeLease(true, promptIfNeeded: false)
        await guardedController.waitForIdle()
        XCTAssertTrue(guardedController.needsClosedDisplayAuthorization)
        XCTAssertTrue(selector12State)
        XCTAssertTrue(armed, "Selector 12 fallback must keep CrashGuard armed in selector12Only scope")
        XCTAssertEqual(armedScopes.last, .selector12Only)
        XCTAssertFalse(managedFlag)

        // Case B: CrashGuard cannot reset Selector 12 -> must NOT leave Selector 12 active.
        var fallbackSelector12 = false
        var fallbackArmed = false
        let unguardedController = ClamshellSleepController(
            dependencies: .init(
                readManagedFlag: { false },
                writeManagedFlag: { _ in true },
                setSelector12: { fallbackSelector12 = $0; return true },
                armCrashGuard: { _ in fallbackArmed = true; return true },
                disarmCrashGuard: { fallbackArmed = false },
                preserveCrashGuardForExit: {},
                isCrashGuardArmed: { fallbackArmed },
                canCrashGuardResetSelector12: { false },
                executePmset: { _, _, _ in .failure(.notAuthorized) },
                executePmsetSync: { _, _ in false },
                readSystemSleepDisabled: { _ in false },
                readSystemSleepDisabledSync: { _ in false },
                drainInFlightPmsetSync: { _ in }
            )
        )

        unguardedController.setKeepAwakeLease(true, promptIfNeeded: false)
        await unguardedController.waitForIdle()
        XCTAssertFalse(fallbackSelector12, "Never leave global Selector 12 set when CrashGuard cannot reset it")
        XCTAssertFalse(fallbackArmed)
    }

    func testP1_3_CrashGuardZeroGapScopeUpgradeAndPipeEOFRecovery() {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("crisper-scope-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let selMarker = dir.appendingPathComponent("sel12")
        let pmsetMarker = dir.appendingPathComponent("pmset")
        let guardProc = SleepDisableCrashGuard(canResetSelector12: true) { scope in
            let cmd = scope == .selector12Only
                ? "trap 'exit 0' TERM INT; while IFS= read -r l || [ -n \"$l\" ]; do :; done; /usr/bin/touch '\(selMarker.path)'"
                : "trap 'exit 0' TERM INT; while IFS= read -r l || [ -n \"$l\" ]; do :; done; /usr/bin/touch '\(selMarker.path)' '\(pmsetMarker.path)'"
            return ("/bin/sh", ["-c", cmd])
        }

        XCTAssertTrue(guardProc.arm(scope: .selector12Only))
        let pid1 = guardProc.childPID
        XCTAssertNotNil(pid1)
        Thread.sleep(forTimeInterval: 0.06)

        XCTAssertTrue(guardProc.arm(scope: .selector12AndPmset))
        let pid2 = guardProc.childPID
        XCTAssertNotNil(pid2)
        XCTAssertNotEqual(pid1, pid2)
        XCTAssertEqual(guardProc.armedScope, .selector12AndPmset)
        Thread.sleep(forTimeInterval: 0.06)
        XCTAssertFalse(FileManager.default.fileExists(atPath: selMarker.path))

        guardProc.preserveArmedForProcessExit()
        XCTAssertTrue(guardProc.isPreservedForExit)
        let status = guardProc.simulateParentCrashAndWait(timeoutSeconds: 3.0)
        XCTAssertEqual(status, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: selMarker.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: pmsetMarker.path))
    }

    // MARK: - P1-4: SDK kIOPMMessageClamshellStateChange == 0xE003_4100

    func testP1_4_ClamshellMessageConstantMatchesSDKAndDispatchesEvents() {
        XCTAssertEqual(RootDomainInterestPolicy.clamshellStateChangeMessageType, 0xE003_4100)
        XCTAssertNotEqual(RootDomainInterestPolicy.clamshellStateChangeMessageType, 0xE000_0100)

        var lastClosed: Bool? = false
        var changedCount = 0
        var fastCount = 0
        var events: [(String, Bool, UInt64?)] = []

        // Wrong historical constant 0xE000_0100 MUST be ignored.
        let ignored = RootDomainInterestPolicy.dispatch(
            messageType: 0xE000_0100,
            readClamshellClosed: { true },
            lastKnownClamshellClosed: &lastClosed,
            onClamshellChanged: { changedCount += 1 },
            onFastHardwareEvent: { fastCount += 1 },
            onEvent: { events.append(($0, $1, $2)) }
        )
        XCTAssertFalse(ignored)
        XCTAssertEqual(changedCount, 0)
        XCTAssertEqual(fastCount, 0)
        XCTAssertTrue(events.isEmpty)

        // Exact SDK constant 0xE003_4100 MUST trigger fast hardware event + ClamshellStateChange.
        let matched = RootDomainInterestPolicy.dispatch(
            messageType: 0xE003_4100,
            readClamshellClosed: { true },
            lastKnownClamshellClosed: &lastClosed,
            onClamshellChanged: { changedCount += 1 },
            onFastHardwareEvent: { fastCount += 1 },
            onEvent: { events.append(($0, $1, $2)) }
        )
        XCTAssertTrue(matched)
        XCTAssertEqual(lastClosed, true)
        XCTAssertEqual(changedCount, 1)
        XCTAssertEqual(fastCount, 1)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events[0].0, "ClamshellStateChange")
        XCTAssertEqual(events[0].1, true)
        XCTAssertEqual(events[0].2, 150)
    }

    // MARK: - P1-5: Pre-Commit Disconnect Validation

    func testP1_5_PreCommitDisconnectCheckCatchesIDReuseAndLastScreenChanges() {
        // Safe: 2 physical displays online, target UUID matches expected ID.
        XCTAssertEqual(
            PhysicalDisplayReconnectPolicy.validateDisconnectPreCommit(.init(
                targetUUID: "UUID-EXT",
                expectedDisplayID: 2,
                onlineDisplayUUIDs: [1: "UUID-BUILTIN", 2: "UUID-EXT"],
                onlinePhysicalDisplayIDs: [1, 2],
                mountedSmartDummyDisplayID: nil,
                onlineDisplayIDs: [1, 2]
            )),
            .proceed
        )

        // ID reused by a different display while waiting for DDC hold -> refuse as displayNotFound.
        XCTAssertEqual(
            PhysicalDisplayReconnectPolicy.validateDisconnectPreCommit(.init(
                targetUUID: "UUID-EXT",
                expectedDisplayID: 2,
                onlineDisplayUUIDs: [1: "UUID-BUILTIN", 2: "UUID-OTHER"],
                onlinePhysicalDisplayIDs: [1, 2],
                mountedSmartDummyDisplayID: nil,
                onlineDisplayIDs: [1, 2]
            )),
            .displayNotFound
        )

        // Fake HDMI unplugged during DDC wait leaving target as sole physical display -> refuse!
        XCTAssertEqual(
            PhysicalDisplayReconnectPolicy.validateDisconnectPreCommit(.init(
                targetUUID: "UUID-BUILTIN",
                expectedDisplayID: 1,
                onlineDisplayUUIDs: [1: "UUID-BUILTIN"],
                onlinePhysicalDisplayIDs: [1],
                mountedSmartDummyDisplayID: nil,
                onlineDisplayIDs: [1]
            )),
            .wouldLeaveNoActiveDisplay
        )

        // Sole physical display permitted ONLY while pre-mounted Smart Dummy is verified online.
        XCTAssertEqual(
            PhysicalDisplayReconnectPolicy.validateDisconnectPreCommit(.init(
                targetUUID: "UUID-BUILTIN",
                expectedDisplayID: 1,
                onlineDisplayUUIDs: [1: "UUID-BUILTIN", 99: "UUID-DUMMY"],
                onlinePhysicalDisplayIDs: [1],
                mountedSmartDummyDisplayID: 99,
                onlineDisplayIDs: [1, 99]
            )),
            .proceed
        )

        // Smart Dummy went offline before commit -> refuse!
        XCTAssertEqual(
            PhysicalDisplayReconnectPolicy.validateDisconnectPreCommit(.init(
                targetUUID: "UUID-BUILTIN",
                expectedDisplayID: 1,
                onlineDisplayUUIDs: [1: "UUID-BUILTIN"],
                onlinePhysicalDisplayIDs: [1],
                mountedSmartDummyDisplayID: 99,
                onlineDisplayIDs: [1]
            )),
            .wouldLeaveNoActiveDisplay
        )
    }

    // MARK: - P1-6: Pending Input Restore Record & CLI Retry

    func testP1_6_PendingInputRestoreRemainsRetryableViaCLIWhenDisplayIsOnline() throws {
        var list: [PhysicalDisplayReconnectPolicy.PendingInputRestore] = []
        PhysicalDisplayReconnectPolicy.recordPendingInputRestore(
            .init(uuid: "UUID-1", name: "Dell", returnInput: 0x11),
            in: &list
        )
        PhysicalDisplayReconnectPolicy.recordPendingInputRestore(
            .init(uuid: "UUID-1", name: "Dell", returnInput: 0x0F),
            in: &list
        )
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list[0].returnInput, 0x0F)

        let settledOnline = CrispControlDisplay(
            id: 5, name: "Dell", brightness: 50, isBuiltin: false, uuid: "UUID-1",
            connected: true, pendingInputRestore: nil
        )
        let pendingOnline = CrispControlDisplay(
            id: 5, name: "Dell", brightness: 50, isBuiltin: false, uuid: "UUID-1",
            connected: true, pendingInputRestore: true
        )
        let connectReq = try JSONEncoder().encode(
            CrispControlRequest(command: .connectDisplay, selector: "UUID-1")
        )

        // Settled online display: idempotent no-op.
        let settledResult = CrispControlModel.handle(connectReq, displays: [settledOnline])
        XCTAssertTrue(settledResult.response.ok)
        XCTAssertNil(settledResult.connectionChange)

        // Online display with pending DDC input restore: MUST emit connect change to retry input restore.
        let pendingResult = CrispControlModel.handle(connectReq, displays: [pendingOnline])
        XCTAssertTrue(pendingResult.response.ok)
        XCTAssertEqual(pendingResult.connectionChange, CrispControlConnectionChange(uuid: "UUID-1", connect: true))

        PhysicalDisplayReconnectPolicy.clearPendingInputRestore(uuid: "UUID-1", in: &list)
        XCTAssertTrue(list.isEmpty)
    }

    // MARK: - P2-1: Conservative Unknown Power & Unreadable Battery Handling

    func testP2_1_UnknownPowerAndMissingLaptopBatteryNeverAssumeACOrAdequateCharge() {
        XCTAssertEqual(
            RootDomainInterestPolicy.resolvePowerSourceState(providingSourceType: nil, hasInternalBattery: true),
            .unknown
        )
        XCTAssertEqual(
            RootDomainInterestPolicy.resolvePowerSourceState(providingSourceType: nil, hasInternalBattery: false),
            .ac
        )

        // On AC Power mode: .unknown suspends instead of keeping global sleep disabled.
        let onACUnknown = KeepAwakePolicy.evaluate(
            config: .init(isEnabled: true, mode: .onACPower),
            powerSource: .unknown,
            batteryPercent: nil,
            hasInternalBattery: true
        )
        XCTAssertEqual(onACUnknown.phase, .suspendedOnBattery)
        XCTAssertFalse(onACUnknown.shouldHoldAssertion)
        XCTAssertFalse(onACUnknown.shouldDisableSystemSleep)

        // Always Awake mode: .unknown OR missing battery % on laptop blocks global sleep disable.
        let alwaysUnknown = KeepAwakePolicy.evaluate(
            config: .init(isEnabled: true, mode: .alwaysAwake),
            powerSource: .unknown,
            batteryPercent: nil,
            hasInternalBattery: true
        )
        XCTAssertFalse(alwaysUnknown.shouldDisableSystemSleep)

        let alwaysMissingBattery = KeepAwakePolicy.evaluate(
            config: .init(isEnabled: true, mode: .alwaysAwake),
            powerSource: .battery,
            batteryPercent: nil,
            hasInternalBattery: true
        )
        XCTAssertFalse(alwaysMissingBattery.shouldDisableSystemSleep)
        XCTAssertTrue(alwaysMissingBattery.isClosedDisplayBatteryCutoffActive)

        // Desktop Mac without internal battery remains unaffected on AC.
        let desktopAC = KeepAwakePolicy.evaluate(
            config: .init(isEnabled: true, mode: .onACPower),
            powerSource: .ac,
            batteryPercent: nil,
            hasInternalBattery: false
        )
        XCTAssertTrue(desktopAC.shouldDisableSystemSleep)

        // Smart Dummy treats .unknown conservatively as suspended.
        let dummyDecision = SmartVirtualDisplayPolicy.evaluate(
            config: .init(isEnabled: true, clamshellGuardEnabled: true),
            input: .init(powerSource: .unknown, isClamshellClosed: true, activePhysicalExternalCount: 0, activeBuiltinCount: 0)
        )
        XCTAssertEqual(dummyDecision.phase, .suspendedOnBattery)
        XCTAssertFalse(dummyDecision.shouldMountVirtualDisplay)
        XCTAssertFalse(dummyDecision.shouldDisableClamshellSleep)
    }

    // MARK: - P2-2: Termination Sequence & Parallel Pipe Subprocess Runner

    func testP2_2_TerminationRunsClamshellShutdownBeforeDisplayOperations() {
        var order: [String] = []
        let confirmed = AppTerminationSequence.run(
            shutdownKeepAwake: { order.append("keepAwake") },
            shutdownClamshellGuard: { order.append("clamshellGuard") },
            teardownMirrors: { order.append("teardownMirrors") },
            restorePhysicalDisplay: { order.append("restorePhysical"); return true },
            shutdownVirtualDisplay: { order.append("virtualDisplay") }
        )
        XCTAssertTrue(confirmed)
        XCTAssertEqual(
            order,
            ["keepAwake", "clamshellGuard", "teardownMirrors", "restorePhysical", "virtualDisplay"]
        )
    }

    func testP2_2_SubprocessRunnerDrainsLargeStdoutAndStderrInParallelWithoutDeadlock() async {
        // Write 128 KB to stdout AND 128 KB to stderr simultaneously — sequential readers deadlock
        // because macOS pipe buffers are 16-64 KB.
        let script = """
        head -c 131072 /dev/zero | tr '\\0' 'A' &
        head -c 131072 /dev/zero | tr '\\0' 'B' >&2 &
        wait
        """
        let output = await SubprocessRunner.run(
            SubprocessRequest(executablePath: "/bin/sh", arguments: ["-c", script], timeout: 5.0)
        )
        XCTAssertTrue(output.succeeded)
        XCTAssertEqual(output.stdout.count, 131_072)
        XCTAssertEqual(output.stderr.count, 131_072)
    }

    func testP2_2_SubprocessRunnerEnforcesTimeoutAndRegistryDrainsAbortableWrite() async {
        let start = Date()
        let timedOut = await SubprocessRunner.run(
            SubprocessRequest(executablePath: "/bin/sleep", arguments: ["10"], timeout: 0.2, captureOutput: false)
        )
        XCTAssertTrue(timedOut.timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2.5)

        let registry = InFlightProcessRegistry()
        let bgTask = Task {
            await SubprocessRunner.run(
                SubprocessRequest(executablePath: "/bin/sleep", arguments: ["10"], timeout: 5.0, captureOutput: false),
                registry: registry,
                abortOnShutdown: true
            )
        }
        let waitDeadline = Date().addingTimeInterval(2.0)
        while registry.activeCount == 0 && Date() < waitDeadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(registry.activeCount, 1)
        registry.drainOrAbortSync(timeout: 0.6)
        XCTAssertEqual(registry.activeCount, 0)
        _ = await bgTask.value
    }

    // MARK: - P2-4: Display Removal Cancels Delayed Tasks & Gamma Fade Identity Guard

    @MainActor
    func testP2_4_DisplayTaskTrackerCancelsTasksOnRemovalAndIDReuse() {
        let tracker = DisplayTaskTracker()
        let task300ms = Task<Void, Never> { _ = try? await Task.sleep(nanoseconds: 3_000_000_000) }
        let task3s = Task<Void, Never> { _ = try? await Task.sleep(nanoseconds: 3_000_000_000) }
        tracker.register(task: task300ms, for: 10, uuid: "UUID-A")
        tracker.register(task: task3s, for: 10, uuid: "UUID-A")
        XCTAssertEqual(tracker.activeTaskCount(for: 10), 2)

        // Display ID 10 reused by UUID-B -> old tasks for UUID-A are cancelled immediately.
        let invalidated = tracker.reconcile(onlineDisplays: [(id: 10, uuid: "UUID-B")])
        XCTAssertEqual(invalidated, [10])
        XCTAssertTrue(task300ms.isCancelled)
        XCTAssertTrue(task3s.isCancelled)
        XCTAssertFalse(
            DisplayTaskTracker.isDisplayStillCurrent(id: 10, uuid: "UUID-A", onlineDisplays: [(id: 10, uuid: "UUID-B")])
        )

        let taskB = Task<Void, Never> { _ = try? await Task.sleep(nanoseconds: 3_000_000_000) }
        tracker.register(task: taskB, for: 10, uuid: "UUID-B")
        let removed = tracker.reconcile(onlineDisplays: [])
        XCTAssertEqual(removed, [10])
        XCTAssertTrue(taskB.isCancelled)
    }

    func testP2_4_GammaFadeGuardRejectsTicksAfterInvalidateOrDisplayIDReuse() {
        let guardObj = GammaFadeGuard()
        var currentUUID: String? = "UUID-A"
        let gen = guardObj.beginFade(displayID: 7, uuid: "UUID-A")

        XCTAssertTrue(guardObj.isValid(displayID: 7, uuid: "UUID-A", generation: gen, currentUUIDForDisplay: { _ in currentUUID }))

        // Same displayID reused by a different physical panel -> tick MUST be rejected.
        currentUUID = "UUID-B"
        XCTAssertFalse(guardObj.isValid(displayID: 7, uuid: "UUID-A", generation: gen, currentUUIDForDisplay: { _ in currentUUID }))

        // Explicit invalidate -> tick MUST be rejected even if UUID reverts.
        currentUUID = "UUID-A"
        guardObj.invalidate(displayID: 7)
        XCTAssertFalse(guardObj.isValid(displayID: 7, uuid: "UUID-A", generation: gen, currentUUIDForDisplay: { _ in currentUUID }))
    }

    // MARK: - P2-5: Queued IPC Deadline, Real Socket Disconnect Detection & Uncertain Timeout Messages

    func testP2_5_ControlQueueGateSkipsExpiredAndDisconnectedClients() throws {
        XCTAssertEqual(
            CrispControlQueueGate.evaluate(now: 10.0, deadline: 20.0, isClientAlive: { true }),
            .execute
        )
        XCTAssertEqual(
            CrispControlQueueGate.evaluate(now: 20.0, deadline: 20.0, isClientAlive: { true }),
            .skippedTimedOut
        )
        XCTAssertEqual(
            CrispControlQueueGate.evaluate(now: 10.0, deadline: 20.0, isClientAlive: { false }),
            .skippedClientDisconnected
        )

        // Real AF_UNIX socketpair liveness verification: live peer -> true, closed peer -> false.
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        defer {
            if fds[0] >= 0 { Darwin.close(fds[0]) }
            if fds[1] >= 0 { Darwin.close(fds[1]) }
        }
        XCTAssertTrue(CrispControlQueueGate.isSocketClientAlive(fds[0]))
        Darwin.close(fds[1])
        fds[1] = -1
        XCTAssertFalse(CrispControlQueueGate.isSocketClientAlive(fds[0]))

        // Every mutating WindowServer command exposes a bounded queue timeout and uncertain recovery guidance.
        let mutatingCommands: [CrispControlRequest.Command] = [
            .connectDisplay, .disconnectDisplay, .toggleDisplay, .setInput,
            .setVirtualDisplay, .setHDR, .applyPreset, .setRotation
        ]
        for command in mutatingCommands {
            let clientTimeout = Double(CrispControlCLIModel.receiveTimeoutSeconds(for: command))
            let queueTimeout = CrispControlCLIModel.serverQueueTimeoutSeconds(for: command)
            XCTAssertGreaterThan(queueTimeout, 0)
            XCTAssertLessThan(queueTimeout, clientTimeout)
            let message = try XCTUnwrap(CrispControlCLIModel.timeoutRecoveryMessage(for: command))
            XCTAssertTrue(message.localizedCaseInsensitiveContains("unknown"), "\(command)")
        }
    }
}
