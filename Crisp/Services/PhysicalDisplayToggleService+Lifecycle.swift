import AppKit
import CoreGraphics
import Foundation
import IOKit
import os.log

// MARK: - Live Pre-Commit Checks & Tracked Input Restore (R2-4 / R2-5)

extension PhysicalDisplayToggleService {
    /// Captures minimal sendable context on `@MainActor` and returns a `@Sendable` closure that
    /// queries live CoreGraphics online displays right before `CGBeginDisplayConfiguration` (R2-4).
    func makeDisconnectPreCommitCheck(
        uuid targetUUID: String,
        expectedDisplayID: CGDirectDisplayID
    ) -> @Sendable () -> ToggleError? {
        let softDisconnectedUUIDs = Set(disconnected.map(\.uuid))
        let mountedSmartDummyID = VirtualDisplayService.shared.mountedSmartDummyDisplayID
        return {
            let live = Self.liveCoreGraphicsTopology(softDisconnectedUUIDs: softDisconnectedUUIDs)
            let outcome = PhysicalDisplayReconnectPolicy.validateDisconnectPreCommit(.init(
                targetUUID: targetUUID,
                expectedDisplayID: expectedDisplayID,
                onlineDisplayUUIDs: live.uuids,
                onlinePhysicalDisplayIDs: live.physicalIDs,
                mountedSmartDummyDisplayID: mountedSmartDummyID,
                onlineDisplayIDs: live.onlineIDs
            ))
            return Self.toggleError(from: outcome)
        }
    }

    func makeSoftReconnectPreCommitCheck(
        uuid targetUUID: String,
        expectedDisplayID: CGDirectDisplayID,
        blinkSleepGuardDisplayID: CGDirectDisplayID?,
        requiresSleepGuardWhenSoleDisplay: Bool
    ) -> @Sendable () -> ToggleError? {
        let softDisconnectedUUIDs = Set(disconnected.map(\.uuid))
        let mountedSmartDummyID = VirtualDisplayService.shared.mountedSmartDummyDisplayID
        return {
            let live = Self.liveCoreGraphicsTopology(softDisconnectedUUIDs: softDisconnectedUUIDs)
            let outcome = PhysicalDisplayReconnectPolicy.validateSoftReconnectPreCommit(.init(
                targetUUID: targetUUID,
                expectedDisplayID: expectedDisplayID,
                onlineDisplayUUIDs: live.uuids,
                onlinePhysicalDisplayIDs: live.physicalIDs,
                blinkSleepGuardDisplayID: blinkSleepGuardDisplayID,
                mountedSmartDummyDisplayID: mountedSmartDummyID,
                onlineDisplayIDs: live.onlineIDs,
                requiresSleepGuardWhenSoleDisplay: requiresSleepGuardWhenSoleDisplay
            ))
            return Self.toggleError(from: outcome)
        }
    }

    private nonisolated static func toggleError(
        from outcome: PhysicalDisplayReconnectPolicy.DisconnectPreCommitOutcome
    ) -> ToggleError? {
        switch outcome {
        case .proceed: return nil
        case .displayNotFound: return .displayNotFound
        case .wouldLeaveNoActiveDisplay: return .wouldLeaveNoActiveDisplay
        }
    }

    private nonisolated static func liveCoreGraphicsTopology(
        softDisconnectedUUIDs: Set<String>
    ) -> (onlineIDs: Set<CGDirectDisplayID>, uuids: [CGDirectDisplayID: String], physicalIDs: Set<CGDirectDisplayID>) {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else {
            return ([], [:], [])
        }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else {
            return ([], [:], [])
        }
        let onlineIDs = Set(ids.prefix(Int(count)))
        var uuids: [CGDirectDisplayID: String] = [:]
        var physicalIDs: Set<CGDirectDisplayID> = []
        for id in onlineIDs {
            let liveUUID: String
            if let cf = CGDisplayCreateUUIDFromDisplayID(id),
               let str = CFUUIDCreateString(nil, cf.takeRetainedValue()) as String? {
                liveUUID = str
            } else {
                liveUUID = "id-\(id)"
            }
            uuids[id] = liveUUID
            if CGDisplayVendorNumber(id) == CrispVirtualDisplayIdentity.vendorID { continue }
            if softDisconnectedUUIDs.contains(liveUUID) { continue }
            if CGDisplayIsBuiltin(id) == 0 {
                let vendor = CGDisplayVendorNumber(id)
                let model = CGDisplayModelNumber(id)
                if vendor == Self.headlessFallbackVendor && model == Self.headlessFallbackModel { continue }
                if vendor == 0 && model == 0 { continue }
            }
            physicalIDs.insert(id)
        }
        return (onlineIDs, uuids, physicalIDs)
    }

    func pauseDisconnectsForTermination() {
        isDisconnectingPausedForTermination = true
    }

    func resumeDisconnectsAfterCancelledTermination() {
        isDisconnectingPausedForTermination = false
    }

    @discardableResult
    func savePendingInputRestores(_ snapshot: [PhysicalDisplayReconnectPolicy.PendingInputRestore]) -> Bool {
        let saved = persistenceStore.saveSnapshot(pending: snapshot, disconnected: disconnected)
        if !saved {
            Self.log.error("Failed to atomically persist pendingInputRestores snapshot")
        }
        return saved
    }

    @discardableResult
    func saveDesired(_ snapshot: [DisconnectedDisplay]) -> Bool {
        let saved = persistenceStore.saveSnapshot(pending: pendingInputRestores, disconnected: snapshot)
        if !saved {
            Self.log.error("Failed to atomically persist disconnected displays snapshot")
        }
        return saved
    }

    @discardableResult
    func saveDesired() -> Bool {
        saveDesired(disconnected)
    }

    func loadReconnectSnapshot() {
        let loaded = persistenceStore.loadSnapshot(as: DisconnectedDisplay.self)
        disconnected = loaded.disconnected
        pendingInputRestores = loaded.pending
    }

    /// R2-5 / R3-5 / R5-5: Atomically persists explicit `pendingInputRestores` and `disconnected`
    /// together; refuses to mutate in-memory state if atomic disk persistence returns `false`.
    @discardableResult
    func beginInputRestoreBeforeDrop(uuid: String, name: String, returnInput: UInt16) -> Bool {
        let store = persistenceStore
        let updated = PhysicalDisplayReconnectPolicy.applyReconnectInputRestoreStart(
            uuid: uuid,
            name: name,
            returnInput: returnInput,
            currentPending: pendingInputRestores,
            currentInFlight: inputRestoreInFlight,
            currentDisconnected: disconnected,
            recordUUID: \.uuid,
            persistTransition: { pendingSnapshot, disconnectedSnapshot in
                store.persistReconnectTransition(pending: pendingSnapshot, disconnected: disconnectedSnapshot)
            }
        )
        guard updated.saved else {
            Self.log.error("Failed to persist reconnect input-restore transition for \(uuid, privacy: .public); preserving disconnected record")
            return false
        }
        pendingInputRestores = updated.pending
        inputRestoreInFlight = updated.inFlight
        disconnected = updated.disconnected
        PresetService.shared.noteConnectionChange()
        VirtualDisplayService.shared.evaluateNow(reason: "PhysicalDisplayReconnected")
        return true
    }

    func completeReconnectAndRestoreInput(uuid: String, name: String, returnInput: UInt16) async -> Bool {
        guard beginInputRestoreBeforeDrop(uuid: uuid, name: name, returnInput: returnInput) else {
            return false
        }
        return await runTrackedInputRestore(uuid: uuid, name: name, returnInput: returnInput)
    }

    /// R2-5 / R6-3: Finalizes a reconnected display by atomically persisting state BEFORE mutating
    /// in-memory `disconnected`; surfaces `.persistenceFailed` on write failure.
    func finalizeReconnectedRecord(
        _ record: DisconnectedDisplay,
        byUser: Bool
    ) async -> Result<Void, ToggleError> {
        if byUser, let returnInput = record.returnInput {
            guard beginInputRestoreBeforeDrop(uuid: record.uuid, name: record.name, returnInput: returnInput) else {
                return .failure(.persistenceFailed)
            }
            let restored = await runTrackedInputRestore(
                uuid: record.uuid,
                name: record.name,
                returnInput: returnInput
            )
            return restored ? .success(()) : .failure(.inputRestoreFailed)
        }
        return completeReconnect(record.uuid) ? .success(()) : .failure(.persistenceFailed)
    }

    /// Executes (or joins an already in-flight) DDC return-input write and clears the persisted
    /// `pendingInputRestores` record ONLY once `writeInputAfterReconnect` explicitly returns `true`.
    func runTrackedInputRestore(uuid: String, name: String, returnInput: UInt16) async -> Bool {
        if let existing = inputRestoreTasks[uuid] {
            return await existing.value
        }
        var nextPending = pendingInputRestores
        PhysicalDisplayReconnectPolicy.recordPendingInputRestore(
            .init(uuid: uuid, name: name, returnInput: returnInput),
            in: &nextPending
        )
        guard savePendingInputRestores(nextPending) else {
            return false
        }
        pendingInputRestores = nextPending
        inputRestoreInFlight.insert(uuid)

        let task = Task<Bool, Never> { @MainActor [weak self] in
            guard let self else { return false }
            let restored: Bool
            if let id = self.onlineID(for: uuid) {
                restored = await DDCService.shared.writeInputAfterReconnect(displayID: id, value: returnInput)
            } else {
                restored = false
            }
            let finished = PhysicalDisplayReconnectPolicy.applyInputRestoreFinish(
                uuid: uuid,
                succeeded: restored,
                currentPending: self.pendingInputRestores,
                currentInFlight: self.inputRestoreInFlight,
                savePending: { snapshot in
                    self.savePendingInputRestores(snapshot)
                }
            )
            self.pendingInputRestores = finished.pending
            self.inputRestoreInFlight = finished.inFlight
            self.inputRestoreTasks.removeValue(forKey: uuid)
            return restored && finished.saved
        }
        inputRestoreTasks[uuid] = task
        return await task.value
    }

    /// R3-4: Re-enables a blinked display ONLY when `resolveStrandedSoftReconnectID` safely resolves
    /// its target; refuses any blind fallback to stale `startID` on UUID mismatch or reassignment.
    func reenableBlinkedDisplay(uuid blinkUUID: String, startID: CGDirectDisplayID) async -> Bool {
        var resolvedAnyTarget = false
        for _ in 0..<3 {
            if onlineID(for: blinkUUID) != nil { return true }
            guard let targetID = PhysicalDisplayReconnectPolicy.resolveStrandedSoftReconnectID(
                markedUUID: blinkUUID, savedDisplayID: startID,
                enumerated: enumeratedDisplays(), onlineIDs: onlineDisplayIDs()
            ) else {
                Self.log.error("soft reconnect re-enable aborted: \(blinkUUID, privacy: .public) could not be resolved; refusing stale displayID \(startID, privacy: .public)")
                return false
            }
            resolvedAnyTarget = true
            Task { _ = await setEnabled(true, displayID: targetID) }
            if await verifyBackOnline(uuid: blinkUUID, timeout: 4.0) { return true }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        if resolvedAnyTarget {
            await reenableUnintentionallyDisabled(includingBlink: blinkUUID)
            return await verifyBackOnline(uuid: blinkUUID, timeout: 2.0)
        }
        return false
    }

    func recoverAfterLateDisable(
        _ completion: AsyncStream<Result<Void, ToggleError>>,
        uuid: String,
        displayID: CGDirectDisplayID,
        releaseSmartDummyHold: Bool
    ) {
        // A display that is still online can disappear until the WindowServer call returns.
        // R3-4: Keep Smart Dummy hold alive until late disable AND stranded recovery finish.
        Task {
            defer {
                softReconnectInFlight.remove(uuid)
                if releaseSmartDummyHold {
                    VirtualDisplayService.shared.releaseLastPhysicalDisconnectHold()
                }
            }
            for await result in completion {
                if case .success = result {
                    _ = await verifyOffline(displayID: displayID, timeout: 0.9)
                }
                softReconnectInFlight.remove(uuid)
                await recoverStrandedSoftReconnect()
            }
        }
    }

    func restoreBlinkMode(
        _ previous: CGDisplayMode, isVariableRefresh: Bool?, displayID: CGDirectDisplayID
    ) async {
        // Re-enumeration renumbers every mode ID, so re-find the previous mode by parameters.
        let modes = DisplayMode.availableModes(for: displayID)
        let matches: (DisplayMode) -> Bool
        let target: DisplayMode
        if let vrr = isVariableRefresh,
           let exact = modes.first(where: Self.same(previous, isVariableRefresh: vrr)) {
            matches = Self.same(previous, isVariableRefresh: vrr)
            target = exact
        } else if let fallback = modes.first(where: Self.same(previous)) {
            matches = Self.same(previous)
            target = fallback
        } else {
            return
        }
        for _ in 0..<4 {
            if CGDisplayCopyDisplayMode(displayID)?.ioDisplayModeID == target.id { break }
            _ = await ResolutionService.shared.reapply(on: displayID, where: matches)
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
    }
}

// MARK: - Late commits & sleep/wake

extension PhysicalDisplayToggleService {
    private static let lateCommitWindow: TimeInterval = 30

    /// A timed-out disconnect: decided by enumeration. If it never lands, reconcile re-applies
    /// the record, or drops it if the display stays lit.
    func watchLateDisconnect(_ uuid: String, displayID: CGDirectDisplayID, otherStates: [DisplayState]) {
        awaitingLateCommit.insert(uuid)
        Task { [weak self] in
            guard let self else { return }
            let landed = await verifyOffline(displayID: displayID, timeout: Self.lateCommitWindow)
            awaitingLateCommit.remove(uuid)
            Self.log.notice("timed-out disconnect of \(uuid, privacy: .public): \(landed ? "landed late" : "not landed after the late-commit window", privacy: .public)")
            if landed {
                await restoreStates(otherStates)
                VirtualDisplayService.shared.evaluateNow(reason: "PhysicalDisplayLateDisconnected")
            }
            displayManager?.refreshDisplays()
        }
    }

    /// A timed-out reconnect: once the display comes back online, drop the disconnected record
    /// and run the same DDC return-input restore + failure persistence flow as immediate reconnects.
    func watchLateReconnect(_ uuid: String, byUser: Bool) {
        awaitingLateCommit.insert(uuid)
        Task { [weak self] in
            guard let self else { return }
            let landed = await verifyBackOnline(uuid: uuid, timeout: Self.lateCommitWindow)
            if landed {
                let record = disconnected.first(where: { $0.uuid == uuid })
                if let record {
                    if !byUser {
                        park(record)
                    } else if record.isBuiltin == true, SettingsService.shared.disconnectBuiltinWhenDocked {
                        standDownUntilUndock = true
                    }
                }
                if byUser, let record, let returnInput = record.returnInput {
                    // R2-5: Persist pendingInputRestores & mark in-flight BEFORE dropping `disconnected`.
                    let restored = await completeReconnectAndRestoreInput(
                        uuid: uuid,
                        name: record.name,
                        returnInput: returnInput
                    )
                    Self.log.notice(
                        "late reconnect input restore for \(uuid, privacy: .public): \(restored ? "ok" : "failed, kept pending", privacy: .public)"
                    )
                } else {
                    completeReconnect(uuid)
                }
            }
            awaitingLateCommit.remove(uuid)
            Self.log.notice("timed-out reconnect of \(uuid, privacy: .public): \(landed ? "landed late, record dropped" : "not landed after the late-commit window", privacy: .public)")
            displayManager?.refreshDisplays()
        }
    }

    /// didWake and screensDidWake both: the blackout restore waits longer near a wake (#168).
    /// willSleep and screensDidSleep: a display enabled while macOS takes the screens down
    /// stays off until logout, so the restore stands down until the next wake (#246).
    func observeSleepAndWake() {
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            wakeObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.noteWake() }
            })
        }
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification] {
            wakeObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.screensAsleep = true }
            })
        }
    }

    private func noteWake() {
        lastWake = .now()
        screensAsleep = false
        Self.log.notice("wake noted: the blackout restore allows \(Self.wakeSettleRepolls, privacy: .public) re-polls for \(Int(Self.wakeSettleSpan), privacy: .public) s")
        // A rescue that stood down while the screens were asleep gets no callback to re-ask it
        // when only the screens wake (a display sleep, or a keyboard wake in clamshell).
        restoreIfNoActiveDisplay()
    }
}

extension PhysicalDisplayToggleService {
    /// True when the built-in display was disconnected while docked, the lid is open, and an
    /// undock caused Smart Dummy to mount before blackout rescue could restore the built-in panel.
    var canRestoreOpenLidBuiltin: Bool {
        SettingsService.shared.disconnectBuiltinWhenDocked
            && !PowerAndTopologyMonitor.readIsClamshellClosed()
            && disconnected.contains { $0.isBuiltin == true }
    }

    /// True when quitting right now must wait/rescue a physical display (R3-6 / R4-4 / R5-4 / R6-2):
    /// covers active disconnect commits, softReconnects in flight, Smart Dummy holds, disconnected
    /// records, and persisted stranded `softReconnect` markers when zero physical displays are online.
    var needsQuitPhysicalDisplayRescue: Bool {
        QuitPhysicalRescueGate.needsRescue(
            isSupported: isSupported,
            onlinePhysicalCount: onlinePhysicalDisplayCount(),
            hasDisconnectedRecords: !disconnected.isEmpty,
            hasStrandedSoftReconnects: !pendingSoftReconnects().isEmpty,
            hasSoftReconnectInFlight: !softReconnectInFlight.isEmpty,
            activeDisconnectTransactionCount: activeDisconnectTransactionCount,
            hasActiveSmartDummyHold: VirtualDisplayService.shared.hasActiveDisconnectHold
        )
    }

    /// R5-4: True while any disconnect commit, softReconnect, or Smart Dummy disconnect hold is in flight.
    private var hasInFlightDisconnectOrBlink: Bool {
        activeDisconnectTransactionCount > 0
            || !softReconnectInFlight.isEmpty
            || VirtualDisplayService.shared.hasActiveDisconnectHold
    }

    /// R6-2: Async pre-quit wait & rescue invoked under `applicationShouldTerminate -> .terminateLater`.
    /// Uses `Task.sleep` to yield `@MainActor` so in-flight disconnects and main-thread Smart Dummy
    /// hold releases complete cleanly without deadlocking, then rescues from `disconnected` OR
    /// stranded `softReconnect` markers if zero physical displays remain online.
    func waitAndRestoreAtLeastOnePhysicalDisplay(
        timeout: TimeInterval = 1.5,
        verifyTimeout: TimeInterval = 1.5
    ) async -> Bool {
        guard isSupported else { return true }
        guard needsQuitPhysicalDisplayRescue else { return true }

        let totalBudget = max(0.3, timeout)
        if hasInFlightDisconnectOrBlink {
            let settleDeadline = Date().addingTimeInterval(min(1.5, totalBudget))
            while hasInFlightDisconnectOrBlink && Date() < settleDeadline {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            if hasInFlightDisconnectOrBlink {
                Self.log.error("quit rescue: in-flight display transaction/hold still active after async wait; cancelling quit")
                return false
            }
        }

        if onlinePhysicalDisplayCount() > 0 { return true }
        return performQuitRescueCommitAndVerify(timeout: totalBudget, verifyTimeout: verifyTimeout)
    }

    /// Synchronous quit-time safety rail used as fallback from forced `applicationWillTerminate`.
    @discardableResult
    func restoreAtLeastOnePhysicalDisplaySync(
        timeout: TimeInterval = 1.5,
        verifyTimeout: TimeInterval = 1.5
    ) -> Bool {
        guard isSupported else { return true }
        guard needsQuitPhysicalDisplayRescue else { return true }

        let totalBudget = max(0.3, timeout)
        if hasInFlightDisconnectOrBlink {
            let settleDeadline = Date().addingTimeInterval(min(1.5, totalBudget))
            while hasInFlightDisconnectOrBlink && Date() < settleDeadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
            if hasInFlightDisconnectOrBlink {
                Self.log.error("quit rescue: in-flight display transaction still active after sync wait")
                return false
            }
        }

        if onlinePhysicalDisplayCount() > 0 { return true }
        return performQuitRescueCommitAndVerify(timeout: totalBudget, verifyTimeout: verifyTimeout)
    }

    private enum QuitRescueCandidate {
        case disconnected(DisconnectedDisplay)
        case strandedSoftReconnect(PhysicalDisplayReconnectPolicy.PendingSoftReconnect)

        var uuid: String {
            switch self {
            case let .disconnected(record): return record.uuid
            case let .strandedSoftReconnect(marker): return marker.uuid
            }
        }
    }

    private func performQuitRescueCommitAndVerify(
        timeout: TimeInterval,
        verifyTimeout: TimeInterval
    ) -> Bool {
        let totalBudget = max(0.3, timeout)
        let started = Date()
        let attempts = quitRescueAttempts()
        guard !attempts.isEmpty else {
            Self.log.error("quit rescue: zero online physical displays and no rescue candidate")
            return false
        }

        var restoredCandidate: QuitRescueCandidate?
        var restoredTargetID: CGDirectDisplayID = kCGNullDirectDisplay
        var pendingDDCRelease: (@Sendable () -> Void)?
        let confirmed = PhysicalDisplayQuitRescuePolicy.executeAndVerifyOnline(
            acquireDDCHold: {
                guard let release = DDCService.shared.holdSync(acquireTimeout: min(0.4, totalBudget * 0.35)) else {
                    Self.log.error("quit rescue: DDC hold acquisition timed out; refusing CGCompleteDisplayConfiguration")
                    return nil
                }
                pendingDDCRelease = release
                return {
                    pendingDDCRelease?()
                    pendingDDCRelease = nil
                }
            },
            commitEnable: {
                let remaining = max(0.2, totalBudget - Date().timeIntervalSince(started))
                let transferredRelease = pendingDDCRelease
                pendingDDCRelease = nil
                let idAttempts = attempts.map { (uuid: $0.candidate.uuid, targetIDs: $0.targetIDs) }
                guard let hit = Self.commitFirstQuitRescueTarget(
                    attempts: idAttempts,
                    budget: remaining,
                    releaseDDC: transferredRelease ?? {}
                ) else {
                    return nil
                }
                restoredCandidate = attempts.first(where: { $0.candidate.uuid == hit.uuid })?.candidate
                restoredTargetID = hit.targetID
                return hit.uuid
            },
            verifyUUIDOnline: { targetUUID in
                Self.waitForPhysicalUUIDOnlineSync(targetUUID: targetUUID, timeout: verifyTimeout)
            }
        )

        guard confirmed, let candidate = restoredCandidate else {
            Self.log.error("quit rescue: failed to verify any restored physical display online")
            return false
        }
        return finalizeRescuedQuitCandidate(candidate, targetID: restoredTargetID)
    }

    private func finalizeRescuedQuitCandidate(
        _ candidate: QuitRescueCandidate,
        targetID: CGDirectDisplayID
    ) -> Bool {
        switch candidate {
        case let .disconnected(record):
            // R4-5 / R5-5: Commit state removal ONLY when single-file atomic write succeeds.
            let updated = PhysicalDisplayReconnectPolicy.applyQuitRescueRemoval(
                target: .init(
                    uuid: record.uuid,
                    name: record.name,
                    reconnectRequested: record.reconnectRequested,
                    returnInput: record.returnInput
                ),
                currentPending: pendingInputRestores,
                currentDisconnected: disconnected,
                recordUUID: \.uuid,
                persistSnapshot: { pendingSnapshot, disconnectedSnapshot in
                    self.persistenceStore.persistReconnectTransition(
                        pending: pendingSnapshot,
                        disconnected: disconnectedSnapshot
                    )
                }
            )
            guard updated.saved else {
                Self.log.error("quit rescue: failed to persist state after restoring \(record.uuid, privacy: .public); preserving record")
                return false
            }
            Self.log.notice("quit rescue: confirmed physical display \(record.uuid, privacy: .public) id \(targetID, privacy: .public) online")
            park(record)
            pendingInputRestores = updated.pending
            disconnected = updated.disconnected
            return true
        case let .strandedSoftReconnect(marker):
            Self.log.notice("quit rescue: confirmed stranded softReconnect display \(marker.uuid, privacy: .public) id \(targetID, privacy: .public) online")
            removePendingSoftReconnect(marker.uuid)
            return true
        }
    }

    private func quitRescueAttempts() -> [(candidate: QuitRescueCandidate, targetIDs: [CGDirectDisplayID])] {
        let candidates = disconnected
            .map { record in (record, resolveCurrentID(for: record) ?? record.displayID) }
            .sorted { wasBuiltin($0.0, id: $0.1) && !wasBuiltin($1.0, id: $1.1) }
        var result: [(candidate: QuitRescueCandidate, targetIDs: [CGDirectDisplayID])] = candidates.compactMap { record, resolvedID in
            let hw = reconnectTargets(for: record, rescuingBlackout: true)
            let ids = hw.isEmpty ? [resolvedID, record.displayID].filter { $0 != kCGNullDirectDisplay } : hw
            return ids.isEmpty ? nil : (.disconnected(record), ids)
        }
        // R6-2: Also include persisted stranded `softReconnect` markers so a failed blink never strands
        // the user in blackout when ordinary `disconnected` is empty.
        let enumerated = enumeratedDisplays()
        let onlineIDs = onlineDisplayIDs()
        let otherIDs = Set(disconnected.lazy.filter { $0.displayID != kCGNullDirectDisplay }.map(\.displayID))
        for marker in pendingSoftReconnects() where !result.contains(where: { $0.candidate.uuid == marker.uuid }) {
            var ids: [CGDirectDisplayID] = []
            if let resolved = PhysicalDisplayReconnectPolicy.resolveStrandedSoftReconnectID(
                markedUUID: marker.uuid,
                savedDisplayID: marker.displayID,
                enumerated: enumerated,
                onlineIDs: onlineIDs
            ) {
                ids = [resolved]
            } else if let savedID = marker.displayID {
                ids = PhysicalDisplayReconnectPolicy.resolveTargetCandidates(
                    record: .init(displayID: savedID, uuid: marker.uuid),
                    enumerated: enumerated,
                    onlineIDs: onlineIDs,
                    otherDisconnectedIDs: otherIDs,
                    rescuingBlackout: true,
                    screensAsleep: screensAsleep,
                    activeDisplayCount: 0
                )
            }
            if !ids.isEmpty {
                result.append((.strandedSoftReconnect(marker), ids))
            }
        }
        return result
    }

    private nonisolated static func commitFirstQuitRescueTarget(
        attempts: [(uuid: String, targetIDs: [CGDirectDisplayID])],
        budget: TimeInterval,
        releaseDDC: @escaping @Sendable () -> Void
    ) -> (uuid: String, targetID: CGDirectDisplayID)? {
        final class RescueResultBox: @unchecked Sendable {
            var restored: (uuid: String, targetID: CGDirectDisplayID)?
        }
        let resultBox = RescueResultBox()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            defer {
                releaseDDC()
                done.signal()
            }
            for (uuid, candidateIDs) in attempts {
                for targetID in candidateIDs {
                    var config: CGDisplayConfigRef?
                    guard CGBeginDisplayConfiguration(&config) == .success, let cfg = config else { continue }
                    let setErr = SLSConfigureDisplayEnabled(cfg, targetID, true)
                    guard setErr == .success else {
                        CGCancelDisplayConfiguration(cfg)
                        continue
                    }
                    guard CGCompleteDisplayConfiguration(cfg, .permanently) == .success else { continue }
                    resultBox.restored = (uuid, targetID)
                    return
                }
            }
        }
        if done.wait(timeout: .now() + budget) == .timedOut {
            Self.log.error("quit rescue: timed out after \(budget, privacy: .public)s waiting for WindowServer restore")
            return nil
        }
        return resultBox.restored
    }

    /// R3-6: Polls live `CGGetOnlineDisplayList` + `CGDisplayIsOnline` for up to `timeout` (1.5s)
    /// to verify that `targetUUID` actually appeared as an online physical display (preventing
    /// sleep-transition false positives where `CGCompleteDisplayConfiguration` returns `.success`).
    private nonisolated static func waitForPhysicalUUIDOnlineSync(
        targetUUID: String,
        timeout: TimeInterval
    ) -> Bool {
        let deadline = Date().addingTimeInterval(max(0.05, timeout))
        while true {
            let live = liveCoreGraphicsTopology(softDisconnectedUUIDs: [])
            if let matchID = live.uuids.first(where: { $0.value == targetUUID })?.key,
               live.physicalIDs.contains(matchID),
               CGDisplayIsOnline(matchID) != 0 {
                return true
            }
            if Date() >= deadline {
                return false
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    /// The disconnected displays that are still plugged in, which the panel offers to
    /// reconnect. An unplugged one keeps its record, so a re-plug turns it off again (#101),
    /// but gets no row: Reconnect cannot bring it back.
    var reconnectable: [DisconnectedDisplay] {
        guard disconnected.contains(where: { $0.isBuiltin != true }) else { return disconnected }
        let attached = attachedExternalDisplays()
        let online = displayManager?.displays.filter { !$0.isBuiltin && $0.isOnline } ?? []
        let onlineEntries: [(uuid: String, name: String, identity: DDCServiceMatcher.Identity)] = online.map {
            ($0.displayUUID, $0.name, Self.hardwareIdentity(for: $0))
        }
        return disconnected.filter { record in
            if record.isBuiltin == true { return true }
            let peers = disconnected.filter { $0.uuid != record.uuid && $0.isBuiltin != true }
            let onlinePeers = onlineEntries.filter { $0.uuid != record.uuid }
            let identities = peers.compactMap(\.hardwareIdentity) + onlinePeers.map(\.identity)
            if attached.contains(where: { name, identity in
                if let saved = record.hardwareIdentity, let identity {
                    return saved.matchesAttachment(identity, excluding: identities)
                }
                guard let name, PhysicalDisplayReconnectPolicy.matchesProductName(record.name, productName: name) else { return false }
                return !(peers.map(\.name) + onlinePeers.map(\.name)).contains {
                    PhysicalDisplayReconnectPolicy.matchesProductName($0, productName: name)
                }
            }) {
                return true
            }
            return PhysicalDisplayReconnectPolicy.hasUnclaimedIdenticalAttachment(
                recordName: record.name, savedIdentity: record.hardwareIdentity,
                attached: attached, onlinePeers: onlinePeers.map { ($0.name, $0.identity) }
            )
        }
    }

    private static func hardwareIdentity(for display: DisplayInfo) -> DDCServiceMatcher.Identity {
        let id = display.displayID
        return .init(vendor: CGDisplayVendorNumber(id), product: CGDisplayModelNumber(id),
                     serial: CGDisplaySerialNumber(id), location: DDCService.shared.channelLocation(for: id))
    }

    /// The framebuffer's EDID attributes disappear at unplug, even when SkyLight still lists its ID.
    private func attachedExternalDisplays() -> [(String?, DDCServiceMatcher.Identity?)] {
        var attached: [(String?, DDCServiceMatcher.Identity?)] = []
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault, IOServiceMatching("IOMobileFramebufferShim"), &iterator
        ) == KERN_SUCCESS else { return attached }
        defer { IOObjectRelease(iterator) }
        var entry = IOIteratorNext(iterator)
        while entry != IO_OBJECT_NULL {
            let attributes = IORegistryEntryCreateCFProperty(
                entry, "DisplayAttributes" as CFString, kCFAllocatorDefault, 0
            )?.takeRetainedValue() as? [String: Any]
            if let product = attributes?["ProductAttributes"] as? [String: Any] {
                var path = [CChar](repeating: 0, count: 1024)
                let location = IORegistryEntryGetPath(entry, kIOServicePlane, &path) == KERN_SUCCESS
                    ? String(bytes: path.prefix(while: { $0 != 0 }).map(UInt8.init(bitPattern:)), encoding: .utf8)
                    : nil
                attached.append((product["ProductName"] as? String,
                                 DDCService.displayIdentity(from: product, location: location)))
            }
            IOObjectRelease(entry)
            entry = IOIteratorNext(iterator)
        }
        return attached
    }
}
