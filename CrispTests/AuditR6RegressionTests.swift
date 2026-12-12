import CoreGraphics
import Darwin
import Foundation
import os
import XCTest

final class AuditR6RegressionTests: XCTestCase {

    // MARK: - R6-1: Never Kill Supervising `sudo` Process on Timeout; Serialize Compensating OFF In-Lock

    func testR6_1_PmsetExecDoesNotKillSupervisingProcessOnTimeoutAndSerializesCompensatingOff() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("crisper-r6-1-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let lockPath = dir.appendingPathComponent("pmset-sleep.lock").path
        let logURL = dir.appendingPathComponent("events.log")
        let startedURL = dir.appendingPathComponent("on-started")
        let cancelledFlag = OSAllocatedUnfairLock(initialState: false)
        let onSpawnResultBox = OSAllocatedUnfairLock<PowerGuardProcess.SpawnResult?>(initialState: nil)

        let executorTask = Task.detached {
            PmsetExecEngine.run(
                config: .init(
                    lockPath: lockPath,
                    arguments: ["-a", "disablesleep", "1"],
                    lockTimeout: 2.0,
                    commandTimeout: 0.1,
                    abortOnStdinEOF: true
                ),
                isCancelled: { cancelledFlag.withLock { $0 } },
                isStdinEOF: { false },
                runCommand: { args, timeout in
                    let isOn = (args == ["-a", "disablesleep", "1"])
                    let script = isOn
                        ? "touch '\(startedURL.path)'; sleep 0.35; printf 'ON_CHILD_DONE\\n' >> '\(logURL.path)'"
                        : "printf 'COMP_OFF_DONE\\n' >> '\(logURL.path)'"
                    let res = PowerGuardProcess.spawnAndWait(
                        executablePath: "/bin/sh",
                        arguments: ["-c", script],
                        timeout: timeout,
                        captureStdout: false,
                        inheritStderr: false,
                        waitWithoutSignalingOnTimeout: isOn
                    )
                    if isOn {
                        onSpawnResultBox.withLock { $0 = res }
                    }
                    return res.timedOut ? 124 : res.exitCode
                },
                readPmsetOutput: { timeout in
                    let res = PowerGuardProcess.spawnAndWait(
                        executablePath: "/bin/sh",
                        arguments: ["-c", "printf 'COMP_READBACK_DONE\\n' >> '\(logURL.path)'; printf 'SleepDisabled 0\\n'"],
                        timeout: max(1.0, timeout),
                        captureStdout: true,
                        inheritStderr: false
                    )
                    return res.stdout
                }
            )
        }

        // Wait until the ON supervising child is actively running, then cancel and queue a lock waiter.
        let startDeadline = Date().addingTimeInterval(2.0)
        while !FileManager.default.fileExists(atPath: startedURL.path) && Date() < startDeadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: startedURL.path), "ON child should have started")

        cancelledFlag.withLock { $0 = true }
        let waiterTask = Task.detached {
            let fd = PowerGuardLock.acquire(path: lockPath, timeout: 4.0)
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

        let onResult = try XCTUnwrap(onSpawnResultBox.withLock { $0 })
        XCTAssertFalse(onResult.timedOut, "Supervising ON child must NOT be killed at commandTimeout")
        XCTAssertEqual(onResult.exitCode, 0, "Supervising ON child must exit naturally before compensating OFF")
        XCTAssertEqual(outcome.exitCode, 130)
        XCTAssertTrue(outcome.compensatedOffConfirmed)

        let lines = try String(contentsOf: logURL, encoding: .utf8)
            .split(whereSeparator: \.isNewline)
            .map(String.init)
        XCTAssertEqual(
            lines,
            ["ON_CHILD_DONE", "COMP_OFF_DONE", "COMP_READBACK_DONE", "WAITER_GOT_LOCK"],
            "Supervising child must finish naturally BEFORE in-lock compensating OFF + readback + unlock"
        )
    }

    // MARK: - R6-2a: Async `.terminateLater` Coordinator Yields `@MainActor` So Hold Release Never Deadlocks

    @MainActor
    func testR6_2a_AsyncTerminateLaterYieldsMainActorSoHoldReleaseCompletesWithoutDeadlock() async {
        var events: [String] = []
        var holdActive = true

        // Simulate a main-thread Smart Dummy hold release queued on `@MainActor`.
        // A synchronous Thread.sleep on main thread would deadlock this; Task.sleep yields cleanly.
        let releaseTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 80_000_000)
            holdActive = false
            events.append("holdReleasedOnMainActor")
        }

        let decision = await AppShouldTerminateCoordinator.evaluateAsync(.init(
            prepareKeepAwake: { events.append("prepareKeepAwake") },
            prepareClamshellGuard: { events.append("prepareClamshellGuard") },
            needsPhysicalRescue: { true },
            waitAndRescuePhysicalDisplay: {
                let deadline = Date().addingTimeInterval(1.0)
                while holdActive && Date() < deadline {
                    try? await Task.sleep(nanoseconds: 20_000_000)
                }
                return !holdActive
            },
            finalizeKeepAwake: { events.append("finalizeKeepAwake") },
            finalizeClamshellGuard: { events.append("finalizeClamshellGuard") },
            resumeAfterCancel: { events.append("resumeAfterCancel") },
            onRescueFailed: { events.append("onRescueFailed") }
        ))
        await releaseTask.value

        XCTAssertEqual(decision, .terminateNow)
        XCTAssertFalse(holdActive)
        XCTAssertEqual(
            events,
            [
                "prepareKeepAwake",
                "prepareClamshellGuard",
                "holdReleasedOnMainActor",
                "finalizeKeepAwake",
                "finalizeClamshellGuard"
            ]
        )

        // Cancel path: rescue returns false -> rollback via resumeAfterCancel and never finalize.
        var cancelEvents: [String] = []
        let cancelDecision = await AppShouldTerminateCoordinator.evaluateAsync(.init(
            prepareKeepAwake: { cancelEvents.append("prepareKeepAwake") },
            prepareClamshellGuard: { cancelEvents.append("prepareClamshellGuard") },
            needsPhysicalRescue: { true },
            waitAndRescuePhysicalDisplay: { false },
            finalizeKeepAwake: { cancelEvents.append("finalizeKeepAwake") },
            finalizeClamshellGuard: { cancelEvents.append("finalizeClamshellGuard") },
            resumeAfterCancel: { cancelEvents.append("resumeAfterCancel") },
            onRescueFailed: { cancelEvents.append("onRescueFailed") }
        ))
        XCTAssertEqual(cancelDecision, .terminateCancel)
        XCTAssertEqual(
            cancelEvents,
            ["prepareKeepAwake", "prepareClamshellGuard", "resumeAfterCancel", "onRescueFailed"]
        )
    }

    // MARK: - R6-2b: Stranded `softReconnect` Markers With Empty `disconnected` Trigger Quit Rescue

    @MainActor
    func testR6_2b_StrandedSoftReconnectMarkerWithEmptyDisconnectedBlocksQuitAndRescues() async throws {
        // Gate must require rescue when zero physical displays are online and stranded softReconnect exists,
        // even when ordinary `disconnected` is completely empty.
        XCTAssertTrue(QuitPhysicalRescueGate.needsRescue(
            isSupported: true,
            onlinePhysicalCount: 0,
            hasDisconnectedRecords: false,
            hasStrandedSoftReconnects: true,
            hasSoftReconnectInFlight: false,
            activeDisconnectTransactionCount: 0,
            hasActiveSmartDummyHold: false
        ))
        XCTAssertFalse(QuitPhysicalRescueGate.needsRescue(
            isSupported: true,
            onlinePhysicalCount: 1,
            hasDisconnectedRecords: false,
            hasStrandedSoftReconnects: true,
            hasSoftReconnectInFlight: false,
            activeDisconnectTransactionCount: 0,
            hasActiveSmartDummyHold: false
        ))
        XCTAssertFalse(QuitPhysicalRescueGate.needsRescue(
            isSupported: true,
            onlinePhysicalCount: 0,
            hasDisconnectedRecords: false,
            hasStrandedSoftReconnects: false,
            hasSoftReconnectInFlight: false,
            activeDisconnectTransactionCount: 0,
            hasActiveSmartDummyHold: false
        ))

        // Stranded marker resolves to current disabled CGDirectDisplayID and verifies online before clearing.
        let marker = PhysicalDisplayReconnectPolicy.PendingSoftReconnect(uuid: "STRANDED-BLINK-UUID", displayID: 77)
        let encoded = try JSONEncoder().encode([marker])
        let decoded = PhysicalDisplayReconnectPolicy.decodePendingSoftReconnects(data: encoded, legacyUUIDs: nil)
        XCTAssertEqual(decoded, [marker])

        let targetID = PhysicalDisplayReconnectPolicy.resolveStrandedSoftReconnectID(
            markedUUID: marker.uuid,
            savedDisplayID: marker.displayID,
            enumerated: [.init(id: 88, cgUUID: marker.uuid)],
            onlineIDs: []
        )
        XCTAssertEqual(targetID, 88)

        var enabledIDs: [CGDirectDisplayID] = []
        let rescued = PhysicalDisplayQuitRescuePolicy.executeAndVerifyOnline(
            acquireDDCHold: { {} },
            commitEnable: {
                guard let id = targetID else { return nil }
                enabledIDs.append(id)
                return marker.uuid
            },
            verifyUUIDOnline: { uuid in uuid == marker.uuid }
        )
        XCTAssertTrue(rescued)
        XCTAssertEqual(enabledIDs, [88])

        // If online verification fails, quit must cancel and roll back instead of tearing down Smart Dummy.
        var rolledBack = false
        let failedDecision = await AppShouldTerminateCoordinator.evaluateAsync(.init(
            prepareKeepAwake: {},
            prepareClamshellGuard: {},
            needsPhysicalRescue: { true },
            waitAndRescuePhysicalDisplay: {
                PhysicalDisplayQuitRescuePolicy.executeAndVerifyOnline(
                    acquireDDCHold: { {} },
                    commitEnable: { marker.uuid },
                    verifyUUIDOnline: { _ in false }
                )
            },
            finalizeKeepAwake: { XCTFail("Must not finalize Keep Awake when stranded rescue fails") },
            finalizeClamshellGuard: { XCTFail("Must not finalize ClamshellGuard when stranded rescue fails") },
            resumeAfterCancel: { rolledBack = true },
            onRescueFailed: {}
        ))
        XCTAssertEqual(failedDecision, .terminateCancel)
        XCTAssertTrue(rolledBack)
    }

    // MARK: - R6-3: Plain Reconnect (No `returnInput`) Refuses Success & Preserves `disconnected` on Persist Failure

    func testR6_3_PlainReconnectWithoutReturnInputRefusesSuccessAndPreservesDisconnectedOnPersistFailure() throws {
        struct Record: Codable, Equatable {
            let uuid: String
            let name: String
        }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("crisper-r6-3-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let primary = Record(uuid: "UUID-PLAIN-1", name: "Studio Display")
        let secondary = Record(uuid: "UUID-PLAIN-2", name: "Built-in Retina")
        let existingPending = PhysicalDisplayReconnectPolicy.PendingInputRestore(
            uuid: "UUID-OTHER",
            name: "Other Monitor",
            returnInput: 0x0F
        )

        // 1. Unwritable persistence path (parent is a regular file): MUST return saved=false & preserve disconnected.
        let blockingFile = dir.appendingPathComponent("not-a-directory")
        FileManager.default.createFile(atPath: blockingFile.path, contents: Data("x".utf8))
        let brokenStore = PhysicalDisplayReconnectPolicy.PersistenceStore(
            stateFileURL: blockingFile.appendingPathComponent("display-reconnect-state.json")
        )

        let failedOutcome = PhysicalDisplayReconnectPolicy.applyPlainReconnectCompletion(
            uuid: primary.uuid,
            currentPending: [existingPending],
            currentDisconnected: [primary, secondary],
            recordUUID: \.uuid,
            persistTransition: { pending, disconnected in
                brokenStore.persistReconnectTransition(pending: pending, disconnected: disconnected)
            }
        )
        XCTAssertFalse(failedOutcome.saved, "Plain reconnect must report persistence failure instead of returning success")
        XCTAssertEqual(
            failedOutcome.disconnected,
            [primary, secondary],
            "In-memory disconnected list must remain unchanged when atomic persistence fails"
        )

        // 2. Writable isolated store: atomically removes only `primary`, preserves `secondary` and `existingPending`.
        let stateURL = dir.appendingPathComponent("display-reconnect-state.json")
        let store = PhysicalDisplayReconnectPolicy.PersistenceStore(stateFileURL: stateURL)
        XCTAssertTrue(store.saveSnapshot(pending: [existingPending], disconnected: [primary, secondary]))

        let okOutcome = PhysicalDisplayReconnectPolicy.applyPlainReconnectCompletion(
            uuid: primary.uuid,
            currentPending: [existingPending],
            currentDisconnected: [primary, secondary],
            recordUUID: \.uuid,
            persistTransition: { pending, disconnected in
                store.persistReconnectTransition(pending: pending, disconnected: disconnected)
            }
        )
        XCTAssertTrue(okOutcome.saved)
        XCTAssertEqual(okOutcome.disconnected, [secondary])

        let reloaded = PhysicalDisplayReconnectPolicy.PersistenceStore(stateFileURL: stateURL)
            .loadSnapshot(as: Record.self)
        XCTAssertEqual(reloaded.disconnected, [secondary])
        XCTAssertEqual(reloaded.pending, [existingPending])
    }
}
