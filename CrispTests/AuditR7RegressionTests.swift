import CoreGraphics
import Darwin
import Foundation
import os
import XCTest

final class AuditR7RegressionTests: XCTestCase {
    private struct SignalTerminateProbeState: Sendable {
        var dispatchCallbackReturned = false
        var callbackReturnedBeforeTerminate = false
        var repliedDecision: AppShouldTerminateDecision?
        var elapsedSeconds: TimeInterval = 0
    }

    // MARK: - R7-1: Compensating OFF and CrashGuard EOF OFF Wait For Supervising Process Natural Exit

    func testR7_1_CompensatingOffAndCrashGuardOffWaitForSupervisingExitBeforeReadbackAndUnlock() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("crisper-r7-1-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Part A: Slow compensating OFF (> commandTimeout) must NOT be killed; readback & unlock follow natural exit.
        let lockPath = dir.appendingPathComponent("pmset-sleep.lock").path
        let logURL = dir.appendingPathComponent("comp-off.log")
        let compOffStartedURL = dir.appendingPathComponent("comp-off-started")
        let cancelledFlag = OSAllocatedUnfairLock(initialState: false)
        let compOffResultBox = OSAllocatedUnfairLock<PowerGuardProcess.SpawnResult?>(initialState: nil)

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
                    if isOn {
                        cancelledFlag.withLock { $0 = true }
                        return PowerGuardProcess.spawnAndWait(
                            executablePath: "/bin/sh",
                            arguments: ["-c", "printf 'ON_DONE\\n' >> '\(logURL.path)'"],
                            timeout: timeout,
                            captureStdout: false,
                            inheritStderr: false,
                            waitWithoutSignalingOnTimeout: true
                        ).exitCode
                    }
                    let res = PowerGuardProcess.spawnAndWait(
                        executablePath: "/bin/sh",
                        arguments: [
                            "-c",
                            "touch '\(compOffStartedURL.path)'; sleep 0.35; printf 'COMP_OFF_CHILD_DONE\\n' >> '\(logURL.path)'"
                        ],
                        timeout: timeout,
                        captureStdout: false,
                        inheritStderr: false,
                        waitWithoutSignalingOnTimeout: true
                    )
                    compOffResultBox.withLock { $0 = res }
                    return res.timedOut ? 124 : res.exitCode
                },
                readPmsetOutput: { timeout in
                    let res = PowerGuardProcess.spawnAndWait(
                        executablePath: "/bin/sh",
                        arguments: [
                            "-c",
                            "printf 'COMP_READBACK_DONE\\n' >> '\(logURL.path)'; printf 'SleepDisabled 0\\n'"
                        ],
                        timeout: max(1.0, timeout),
                        captureStdout: true,
                        inheritStderr: false
                    )
                    return res.stdout
                }
            )
        }

        let startDeadline = Date().addingTimeInterval(2.0)
        while !FileManager.default.fileExists(atPath: compOffStartedURL.path) && Date() < startDeadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: compOffStartedURL.path))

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

        let compOffResult = try XCTUnwrap(compOffResultBox.withLock { $0 })
        XCTAssertFalse(compOffResult.timedOut, "Slow compensating OFF must NOT be killed at commandTimeout")
        XCTAssertEqual(compOffResult.exitCode, 0)
        XCTAssertEqual(outcome.exitCode, 130)
        XCTAssertTrue(outcome.compensatedOffConfirmed)

        let lines = try String(contentsOf: logURL, encoding: .utf8)
            .split(whereSeparator: \.isNewline)
            .map(String.init)
        XCTAssertEqual(lines, ["ON_DONE", "COMP_OFF_CHILD_DONE", "COMP_READBACK_DONE", "WAITER_GOT_LOCK"])

        // Part B: CrashGuard EOF recovery OFF (> timeout) also waits naturally inside flock before readback.
        let crashLogURL = dir.appendingPathComponent("crash-off.log")
        let crashOffResultBox = OSAllocatedUnfairLock<PowerGuardProcess.SpawnResult?>(initialState: nil)
        let recovery = CrashGuardRecoveryEngine.runEOFRecovery(
            config: .init(lockPath: lockPath, resetPmset: true),
            clearSelector12: { true },
            runPmsetOff: {
                let res = PowerGuardProcess.spawnAndWait(
                    executablePath: "/bin/sh",
                    arguments: ["-c", "sleep 0.25; printf 'CRASH_OFF_CHILD_DONE\\n' >> '\(crashLogURL.path)'"],
                    timeout: 0.08,
                    captureStdout: false,
                    inheritStderr: false,
                    waitWithoutSignalingOnTimeout: true
                )
                crashOffResultBox.withLock { $0 = res }
                return res.exitCode
            },
            readSleepDisabled: {
                _ = PowerGuardProcess.spawnAndWait(
                    executablePath: "/bin/sh",
                    arguments: ["-c", "printf 'CRASH_READBACK_DONE\\n' >> '\(crashLogURL.path)'"],
                    timeout: 1.0,
                    captureStdout: false,
                    inheritStderr: false
                )
                return false
            }
        )

        let crashOffResult = try XCTUnwrap(crashOffResultBox.withLock { $0 })
        XCTAssertFalse(crashOffResult.timedOut)
        XCTAssertEqual(crashOffResult.exitCode, 0)
        XCTAssertTrue(recovery.lockAcquired)
        XCTAssertTrue(recovery.pmsetResetConfirmed)
        let crashLines = try String(contentsOf: crashLogURL, encoding: .utf8)
            .split(whereSeparator: \.isNewline)
            .map(String.init)
        XCTAssertEqual(crashLines, ["CRASH_OFF_CHILD_DONE", "CRASH_READBACK_DONE"])
    }

    // MARK: - R7-2: Signal Termination Dispatched From DispatchQueue.main Completes Async `.terminateLater` Reply

    func testR7_2_SignalTerminationViaMainRunLoopCompletesAsyncTerminateLaterReplyWithoutDeadlock() {
        let done = expectation(description: "RunLoop-scheduled terminate completes async .terminateLater reply")
        let state = OSAllocatedUnfairLock(initialState: SignalTerminateProbeState())

        // Simulate `DispatchSource.makeSignalSource(..., queue: .main)` firing inside `_dispatch_main_queue_callback_4CF`.
        DispatchQueue.main.async {
            AppShouldTerminateCoordinator.scheduleTerminationOnMainRunLoop {
                let started = Date()
                let returnedFirst = state.withLock { $0.dispatchCallbackReturned }
                state.withLock { $0.callbackReturnedBeforeTerminate = returnedFirst }

                // Simulate `NSApp.terminate(nil)` -> `applicationShouldTerminate` returning `.terminateLater`
                // and synchronously spinning the main RunLoop while awaiting the async `@MainActor` reply.
                let replyBox = OSAllocatedUnfairLock<AppShouldTerminateDecision?>(initialState: nil)
                Task { @MainActor in
                    let decision = await AppShouldTerminateCoordinator.evaluateAsync(.init(
                        prepareKeepAwake: {},
                        prepareClamshellGuard: {},
                        needsPhysicalRescue: { true },
                        waitAndRescuePhysicalDisplay: {
                            try? await Task.sleep(nanoseconds: 60_000_000)
                            return true
                        },
                        finalizeKeepAwake: {},
                        finalizeClamshellGuard: {},
                        resumeAfterCancel: {},
                        onRescueFailed: {}
                    ))
                    replyBox.withLock { $0 = decision }
                    CFRunLoopStop(CFRunLoopGetMain())
                }

                let modalDeadline = Date().addingTimeInterval(2.0)
                while replyBox.withLock({ $0 }) == nil && Date() < modalDeadline {
                    CFRunLoopRunInMode(.defaultMode, 0.2, true)
                }

                let finalDecision = replyBox.withLock { $0 }
                let elapsed = Date().timeIntervalSince(started)
                state.withLock {
                    $0.repliedDecision = finalDecision
                    $0.elapsedSeconds = elapsed
                }
                done.fulfill()
            }
            state.withLock { $0.dispatchCallbackReturned = true }
        }

        wait(for: [done], timeout: 3.0)

        let snapshot = state.withLock { $0 }
        XCTAssertTrue(
            snapshot.callbackReturnedBeforeTerminate,
            "DispatchQueue.main signal handler must return before terminate enters modal RunLoop"
        )
        XCTAssertEqual(snapshot.repliedDecision, .terminateNow)
        XCTAssertLessThan(snapshot.elapsedSeconds, 1.5, "Async .terminateLater reply must not stall or deadlock")
    }

    // MARK: - R7-3: Stranded `softReconnect` Marker Retained Across Empty/Placeholder & Stale ID Until UUID Confirmed

    @MainActor
    func testR7_3_StrandedSoftReconnectMarkerRetainedOnEmptyPlaceholderAndRescuedOnInterleavedQuit() async {
        let strandedUUID = "STRANDED-EXT-UUID"
        var pendingMarkers = [
            PhysicalDisplayReconnectPolicy.PendingSoftReconnect(uuid: strandedUUID, displayID: 77)
        ]

        // 1. Refresh during transient empty/placeholder WindowServer enumeration: target cannot resolve,
        //    marker MUST be retained instead of deleted.
        let unresolved = PhysicalDisplayReconnectPolicy.resolveStrandedSoftReconnectID(
            markedUUID: strandedUUID,
            savedDisplayID: 77,
            enumerated: [],
            onlineIDs: []
        )
        XCTAssertNil(unresolved)
        XCTAssertFalse(PhysicalDisplayReconnectPolicy.shouldClearStrandedSoftReconnectMarker(
            markedUUID: strandedUUID,
            onlinePhysicalUUIDs: [],
            isEvaluatingTermination: false
        ))
        XCTAssertEqual(pendingMarkers.count, 1)

        // 2. Stale displayID 77 reused by a different online monitor: MUST NOT clear marker by displayID alone.
        XCTAssertFalse(PhysicalDisplayReconnectPolicy.shouldClearStrandedSoftReconnectMarker(
            markedUUID: strandedUUID,
            onlinePhysicalUUIDs: ["OTHER-MONITOR-UUID"],
            isEvaluatingTermination: false
        ))
        XCTAssertEqual(pendingMarkers.count, 1)

        // 3. Delayed quit interleaves while `disconnected` is empty and zero physical displays are online:
        //    quit gate MUST catch the retained marker, ordinary recovery must not clear during termination,
        //    and quit rescue restores & verifies the UUID online before clearing.
        XCTAssertTrue(QuitPhysicalRescueGate.needsRescue(
            isSupported: true,
            onlinePhysicalCount: 0,
            hasDisconnectedRecords: false,
            hasStrandedSoftReconnects: !pendingMarkers.isEmpty,
            hasSoftReconnectInFlight: false,
            activeDisconnectTransactionCount: 0,
            hasActiveSmartDummyHold: false
        ))
        XCTAssertFalse(PhysicalDisplayReconnectPolicy.shouldClearStrandedSoftReconnectMarker(
            markedUUID: strandedUUID,
            onlinePhysicalUUIDs: [strandedUUID],
            isEvaluatingTermination: true
        ))

        let decision = await AppShouldTerminateCoordinator.evaluateAsync(.init(
            prepareKeepAwake: {},
            prepareClamshellGuard: {},
            needsPhysicalRescue: { !pendingMarkers.isEmpty },
            waitAndRescuePhysicalDisplay: {
                let rescued = PhysicalDisplayQuitRescuePolicy.executeAndVerifyOnline(
                    acquireDDCHold: { {} },
                    commitEnable: { pendingMarkers.first?.uuid },
                    verifyUUIDOnline: { $0 == strandedUUID }
                )
                if rescued {
                    pendingMarkers.removeAll { $0.uuid == strandedUUID }
                }
                return rescued
            },
            finalizeKeepAwake: {},
            finalizeClamshellGuard: {},
            resumeAfterCancel: { XCTFail("Should not cancel when stranded display is verified online") },
            onRescueFailed: {}
        ))
        XCTAssertEqual(decision, .terminateNow)
        XCTAssertTrue(pendingMarkers.isEmpty)

        // 4. Outside termination, marker clears ONLY once target UUID is confirmed among live online physical UUIDs.
        XCTAssertTrue(PhysicalDisplayReconnectPolicy.shouldClearStrandedSoftReconnectMarker(
            markedUUID: strandedUUID,
            onlinePhysicalUUIDs: [strandedUUID],
            isEvaluatingTermination: false
        ))
    }
}
