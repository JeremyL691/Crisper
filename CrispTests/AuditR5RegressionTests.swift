import CoreGraphics
import Darwin
import Foundation
import os
import XCTest

final class AuditR5RegressionTests: XCTestCase {

    // MARK: - R5-1: Timeout While Child Still Running Never Reads terminationStatus & Reaps Slot Later

    func testR5_1_AllowForceKillFalseTimeoutWhileStillRunningDoesNotCrashAndReleasesSlotOnLateExit() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("crisper-r5-1-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let exitedURL = dir.appendingPathComponent("child-exited")
        let registry = InFlightProcessRegistry()

        // Child ignores SIGTERM and sleeps 0.9s — strictly longer than timeout (0.1s) + grace (0.5s) = 0.6s.
        let script = "trap '' TERM; sleep 0.9; touch '\(exitedURL.path)'"
        let output = await SubprocessRunner.run(
            SubprocessRequest(
                executablePath: "/bin/sh",
                arguments: ["-c", script],
                timeout: 0.1,
                captureOutput: true,
                keepStdinOpenUntilExit: true,
                allowForceKill: false
            ),
            registry: registry,
            abortOnShutdown: true
        )

        XCTAssertTrue(output.timedOut, "Must return timedOut without crashing on Process.terminationStatus")
        XCTAssertEqual(output.exitCode, -2)
        XCTAssertEqual(
            registry.activeCount,
            1,
            "Registry slot must stay held while the non-force-killed child is still running"
        )

        // Wait for the child to exit naturally and verify terminationHandler reaps & releases the slot.
        let deadline = Date().addingTimeInterval(3.0)
        while (registry.activeCount > 0 || !FileManager.default.fileExists(atPath: exitedURL.path))
            && Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: exitedURL.path))
        XCTAssertEqual(registry.activeCount, 0, "terminationHandler must release registry slot once child exits")
    }

    // MARK: - R5-2: Process Group Isolation & Full Child Reap on Timeout

    func testR5_2_SpawnAndWaitIsolatesProcessGroupAndReapsChildrenOnTimeout() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("crisper-r5-2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let pidFile = dir.appendingPathComponent("child.pid")
        // Spawn a background grandchild in the same process group; POSIX_SPAWN_SETPGROUP + kill(-pid) must reap both.
        let script = "echo $$ > '\(pidFile.path)'; sleep 5 & wait"
        let result = PowerGuardProcess.spawnAndWait(
            executablePath: "/bin/sh",
            arguments: ["-c", script],
            timeout: 0.15,
            captureStdout: false,
            inheritStderr: false
        )

        XCTAssertTrue(result.timedOut)
        if let text = try? String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           let pgid = pid_t(text), pgid > 0 {
            let probe = Darwin.kill(-pgid, 0)
            XCTAssertEqual(probe, -1)
            XCTAssertEqual(errno, ESRCH, "Entire spawned process group -pid must be terminated on timeout")
        }
    }

    // MARK: - R5-3: Cancel Arriving During ON Readback Triggers In-Lock Compensating OFF

    func testR5_3_CancelDuringOnReadbackRunsInLockCompensatingOffBeforeUnlock() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("crisper-r5-3-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let lockPath = dir.appendingPathComponent("pmset-sleep.lock").path
        let logURL = dir.appendingPathComponent("events.log")
        let cancelledFlag = OSAllocatedUnfairLock(initialState: false)
        let readbackEntered = DispatchSemaphore(value: 0)
        let releaseReadback = DispatchSemaphore(value: 0)
        let readbackCount = OSAllocatedUnfairLock(initialState: 0)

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
                    let label = (args == ["-a", "disablesleep", "1"]) ? "ON_DONE" : "COMP_OFF_DONE"
                    return PowerGuardProcess.spawnAndWait(
                        executablePath: "/bin/sh",
                        arguments: ["-c", "printf '\(label)\\n' >> '\(logURL.path)'"],
                        timeout: timeout,
                        captureStdout: false,
                        inheritStderr: false
                    ).exitCode
                },
                readPmsetOutput: { timeout in
                    let pass = readbackCount.withLock { count -> Int in
                        count += 1
                        return count
                    }
                    if pass == 1 {
                        // First readback (after ON): stall until test triggers cancellation + queues waiter.
                        readbackEntered.signal()
                        _ = releaseReadback.wait(timeout: .now() + 2.0)
                        _ = PowerGuardProcess.spawnAndWait(
                            executablePath: "/bin/sh",
                            arguments: ["-c", "printf 'ON_READBACK_DONE\\n' >> '\(logURL.path)'"],
                            timeout: timeout,
                            captureStdout: false,
                            inheritStderr: false
                        )
                        return Data("SleepDisabled 1\n".utf8)
                    }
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

        XCTAssertEqual(readbackEntered.wait(timeout: .now() + 2.0), .success)

        // Trigger cancel during ON readback AND queue a contending waiter on flock.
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

        try? await Task.sleep(nanoseconds: 50_000_000)
        releaseReadback.signal()

        let outcome = await executorTask.value
        await waiterTask.value

        XCTAssertEqual(outcome.exitCode, 130)
        XCTAssertTrue(outcome.compensatedOffConfirmed)
        let lines = try String(contentsOf: logURL, encoding: .utf8)
            .split(whereSeparator: \.isNewline)
            .map(String.init)
        XCTAssertEqual(
            lines,
            ["ON_DONE", "ON_READBACK_DONE", "COMP_OFF_DONE", "COMP_READBACK_DONE", "WAITER_GOT_LOCK"],
            "Cancel during ON readback must run compensating OFF + readback before releasing flock"
        )
    }

    // MARK: - R5-4: In-Flight Transactions Never Skip Pre-Quit Wait Even When Display Is Online

    func testR5_4_InFlightDisplayTransactionsBlockQuitEvenWhenOnlinePhysicalDisplayCountIsPositive() {
        XCTAssertTrue(QuitPhysicalRescueGate.needsRescue(
            isSupported: true, onlinePhysicalCount: 1, hasDisconnectedRecords: false,
            hasSoftReconnectInFlight: false, activeDisconnectTransactionCount: 1, hasActiveSmartDummyHold: false
        ))
        XCTAssertTrue(QuitPhysicalRescueGate.needsRescue(
            isSupported: true, onlinePhysicalCount: 2, hasDisconnectedRecords: false,
            hasSoftReconnectInFlight: true, activeDisconnectTransactionCount: 0, hasActiveSmartDummyHold: false
        ))
        XCTAssertTrue(QuitPhysicalRescueGate.needsRescue(
            isSupported: true, onlinePhysicalCount: 1, hasDisconnectedRecords: false,
            hasSoftReconnectInFlight: false, activeDisconnectTransactionCount: 0, hasActiveSmartDummyHold: true
        ))
        // Once all in-flight flags settle and >=1 physical display remains online, quit is allowed.
        XCTAssertFalse(QuitPhysicalRescueGate.needsRescue(
            isSupported: true, onlinePhysicalCount: 1, hasDisconnectedRecords: false,
            hasSoftReconnectInFlight: false, activeDisconnectTransactionCount: 0, hasActiveSmartDummyHold: false
        ))
    }

    // MARK: - R5-5: Persistence Failures Never Swallow Error or Drop In-Memory Disconnected Records

    func testR5_5_PersistenceFailurePreservesDisconnectedRecordAndReportsFailure() throws {
        struct Record: Codable, Equatable {
            let uuid: String
            let name: String
            let reconnectRequested: Bool?
            let returnInput: UInt16?
        }

        // Real PersistenceStore pointed under a regular file (parent mkdir fails) MUST return false.
        let blockingFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("crisper-r5-5-block-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: blockingFile.path, contents: Data("x".utf8))
        defer { try? FileManager.default.removeItem(at: blockingFile) }

        let brokenStore = PhysicalDisplayReconnectPolicy.PersistenceStore(
            stateFileURL: blockingFile.appendingPathComponent("display-reconnect-state.json")
        )
        let record = Record(uuid: "UUID-EXT", name: "External 4K", reconnectRequested: true, returnInput: 0x0F)
        XCTAssertFalse(brokenStore.persistReconnectTransition(pending: [], disconnected: [record]))

        // applyQuitRescueRemoval MUST keep disconnected untouched and return saved=false on write failure.
        let rescueResult = PhysicalDisplayReconnectPolicy.applyQuitRescueRemoval(
            target: .init(uuid: record.uuid, name: record.name, reconnectRequested: true, returnInput: 0x0F),
            currentPending: [],
            currentDisconnected: [record],
            recordUUID: \.uuid,
            persistSnapshot: { pending, disconnected in
                brokenStore.persistReconnectTransition(pending: pending, disconnected: disconnected)
            }
        )
        XCTAssertFalse(rescueResult.saved, "Write failure must NOT be swallowed")
        XCTAssertEqual(rescueResult.disconnected, [record], "Disconnected record must remain intact when disk write fails")
        XCTAssertTrue(rescueResult.pending.isEmpty)

        // applyReconnectInputRestoreStart MUST also preserve disconnected on write failure.
        let startResult = PhysicalDisplayReconnectPolicy.applyReconnectInputRestoreStart(
            uuid: record.uuid,
            name: record.name,
            returnInput: 0x0F,
            currentPending: [],
            currentInFlight: [],
            currentDisconnected: [record],
            recordUUID: \.uuid,
            persistTransition: { _, _ in false }
        )
        XCTAssertFalse(startResult.saved)
        XCTAssertEqual(startResult.disconnected, [record])
        XCTAssertTrue(startResult.pending.isEmpty)
        XCTAssertTrue(startResult.inFlight.isEmpty)
    }

    // MARK: - R5-6: Brand-New Display Queue Created During holdSync Stays Blocked Until Release

    func testR5_6_BrandNewDisplayQueueRequestedDuringHoldSyncIsBlockedUntilRelease() throws {
        let pool = DDCOperationQueuePool()
        let release = try XCTUnwrap(pool.holdSync(acquireTimeout: 0.2))

        let executedCount = OSAllocatedUnfairLock(initialState: 0)
        let allDone = expectation(description: "all queued DDC ops on brand-new displayID run after release")
        allDone.expectedFulfillmentCount = 4

        // Concurrently request a NEVER-SEEN displayID while holdSync is active and enqueue DDC tasks.
        let group = DispatchGroup()
        for _ in 0..<4 {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                let q = pool.queue(for: 999)
                q.async {
                    executedCount.withLock { $0 += 1 }
                    allDone.fulfill()
                }
                group.leave()
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 1.0), .success)

        // Wait past acquireTimeout: zero ops on the newly created display queue may bypass the hold.
        Thread.sleep(forTimeInterval: 0.25)
        XCTAssertEqual(
            executedCount.withLock { $0 },
            0,
            "Brand-new display queue created during holdSync must park barriers BEFORE publishing"
        )

        release()
        wait(for: [allDone], timeout: 1.5)
        XCTAssertEqual(executedCount.withLock { $0 }, 4)
    }
}
