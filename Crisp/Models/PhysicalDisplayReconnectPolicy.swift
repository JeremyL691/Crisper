import CoreGraphics
import Foundation

private struct DisplayReconnectStateEnvelope<Record: Codable>: Codable {
    var pendingInputRestores: [PhysicalDisplayReconnectPolicy.PendingInputRestore]
    var disconnected: [Record]
}

private struct EmptyDisconnectedRecord: Codable {}

/// Pure decision core for resolving which `CGDirectDisplayID` to pass to
/// `SLSConfigureDisplayEnabled(..., true)` when reconnecting a disabled physical display
/// or recovering a stranded `softReconnect` blink.
///
/// While a display is disabled via `SLSConfigureDisplayEnabled(..., false)`,
/// `CGDisplayCreateUUIDFromDisplayID` commonly returns `nil`, and during a zero-display
/// blackout `SLSGetDisplayList` can collapse to a placeholder that omits disabled IDs.
/// Falling back to the last-known `CGDirectDisplayID` is safe only when that ID is offline,
/// does not belong to another disconnected record, and does not enumerate with a different
/// non-nil CoreGraphics UUID.
enum PhysicalDisplayReconnectPolicy {
    struct EnumeratedDisplay: Equatable, Sendable {
        let id: CGDirectDisplayID
        let cgUUID: String?
        let hardwareIdentity: DDCServiceMatcher.Identity?

        init(
            id: CGDirectDisplayID,
            cgUUID: String?,
            hardwareIdentity: DDCServiceMatcher.Identity? = nil
        ) {
            self.id = id
            self.cgUUID = cgUUID
            self.hardwareIdentity = hardwareIdentity
        }
    }

    struct TargetQuery: Equatable, Sendable {
        let displayID: CGDirectDisplayID
        let uuid: String
        let hardwareIdentity: DDCServiceMatcher.Identity?

        init(
            displayID: CGDirectDisplayID,
            uuid: String,
            hardwareIdentity: DDCServiceMatcher.Identity? = nil
        ) {
            self.displayID = displayID
            self.uuid = uuid
            self.hardwareIdentity = hardwareIdentity
        }
    }

    struct PendingSoftReconnect: Codable, Equatable, Sendable {
        let uuid: String
        let displayID: CGDirectDisplayID?
    }

    /// Snapshot passed immediately before `CGBeginDisplayConfiguration` (after DDC hold settles)
    /// to ensure the target UUID still owns `expectedDisplayID` and disabling it will not black
    /// out the machine.
    struct DisconnectPreCommitInput: Equatable, Sendable {
        let targetUUID: String
        let expectedDisplayID: CGDirectDisplayID
        let onlineDisplayUUIDs: [CGDirectDisplayID: String]
        let onlinePhysicalDisplayIDs: Set<CGDirectDisplayID>
        let mountedSmartDummyDisplayID: CGDirectDisplayID?
        let onlineDisplayIDs: Set<CGDirectDisplayID>
    }

    enum DisconnectPreCommitOutcome: Equatable, Sendable {
        case proceed
        case displayNotFound
        case wouldLeaveNoActiveDisplay
    }

    /// Re-verifies target UUID identity and remaining viewable screen count right at the commit
    /// boundary (under DDC hold) so topology changes during DDC wait can never disable a reused
    /// display ID or turn off the last live screen.
    static func validateDisconnectPreCommit(_ input: DisconnectPreCommitInput) -> DisconnectPreCommitOutcome {
        guard input.expectedDisplayID != kCGNullDirectDisplay,
              input.onlineDisplayIDs.contains(input.expectedDisplayID),
              input.onlineDisplayUUIDs[input.expectedDisplayID] == input.targetUUID else {
            return .displayNotFound
        }
        let remainingPhysical = input.onlinePhysicalDisplayIDs.subtracting([input.expectedDisplayID])
        if !remainingPhysical.isEmpty {
            return .proceed
        }
        if let dummyID = input.mountedSmartDummyDisplayID,
           dummyID != kCGNullDirectDisplay,
           input.onlineDisplayIDs.contains(dummyID) {
            return .proceed
        }
        return .wouldLeaveNoActiveDisplay
    }

    /// Snapshot passed immediately before `softReconnect`'s disable commit (inside DDC hold)
    /// so a stale or reassigned `displayID` is never disabled, and a portable sole-screen blink
    /// never proceeds if its throwaway blink guard or Smart Dummy vanished (R2-4).
    struct SoftReconnectPreCommitInput: Equatable, Sendable {
        let targetUUID: String
        let expectedDisplayID: CGDirectDisplayID
        let onlineDisplayUUIDs: [CGDirectDisplayID: String]
        let onlinePhysicalDisplayIDs: Set<CGDirectDisplayID>
        let blinkSleepGuardDisplayID: CGDirectDisplayID?
        let mountedSmartDummyDisplayID: CGDirectDisplayID?
        let onlineDisplayIDs: Set<CGDirectDisplayID>
        let requiresSleepGuardWhenSoleDisplay: Bool
    }

    static func validateSoftReconnectPreCommit(
        _ input: SoftReconnectPreCommitInput
    ) -> DisconnectPreCommitOutcome {
        guard input.expectedDisplayID != kCGNullDirectDisplay,
              input.onlineDisplayIDs.contains(input.expectedDisplayID),
              input.onlineDisplayUUIDs[input.expectedDisplayID] == input.targetUUID else {
            return .displayNotFound
        }
        let remainingPhysical = input.onlinePhysicalDisplayIDs.subtracting([input.expectedDisplayID])
        if !remainingPhysical.isEmpty || !input.requiresSleepGuardWhenSoleDisplay {
            return .proceed
        }
        if let guardID = input.blinkSleepGuardDisplayID,
           guardID != kCGNullDirectDisplay,
           input.onlineDisplayIDs.contains(guardID) {
            return .proceed
        }
        if let dummyID = input.mountedSmartDummyDisplayID,
           dummyID != kCGNullDirectDisplay,
           input.onlineDisplayIDs.contains(dummyID) {
            return .proceed
        }
        return .wouldLeaveNoActiveDisplay
    }

    /// Persisted retryable record for a display that is already back online in macOS, whose DDC
    /// switch back to the Mac input failed and still needs user/CLI retry (P1-6 / R2-5).
    struct PendingInputRestore: Identifiable, Codable, Equatable, Sendable {
        let uuid: String
        var name: String
        var returnInput: UInt16
        var id: String { uuid }
    }

    static func recordPendingInputRestore(
        _ restore: PendingInputRestore,
        in list: inout [PendingInputRestore]
    ) {
        list.removeAll { $0.uuid == restore.uuid }
        list.append(restore)
    }

    static func clearPendingInputRestore(
        uuid: String,
        in list: inout [PendingInputRestore]
    ) {
        list.removeAll { $0.uuid == uuid }
    }

    /// Pure state-transition helper enforcing R2-5 ordering:
    /// 1) Persist `pendingInputRestores` and mark `inFlightInputRestores` BEFORE dropping `disconnected`;
    /// 2) Clear `pendingInputRestores` ONLY after `writeInputAfterReconnect` confirms `true`.
    static func beginInputRestoreBeforeDroppingDisconnected(
        uuid: String,
        name: String,
        returnInput: UInt16,
        pendingInputRestores: inout [PendingInputRestore],
        inFlightInputRestores: inout Set<String>,
        onPersistPending: ([PendingInputRestore]) -> Void,
        onDropDisconnected: () -> Void
    ) {
        recordPendingInputRestore(
            PendingInputRestore(uuid: uuid, name: name, returnInput: returnInput),
            in: &pendingInputRestores
        )
        inFlightInputRestores.insert(uuid)
        onPersistPending(pendingInputRestores)
        onDropDisconnected()
    }

    static func finishInputRestore(
        uuid: String,
        succeeded: Bool,
        pendingInputRestores: inout [PendingInputRestore],
        inFlightInputRestores: inout Set<String>,
        onPersistPending: ([PendingInputRestore]) -> Void
    ) {
        inFlightInputRestores.remove(uuid)
        if succeeded {
            clearPendingInputRestore(uuid: uuid, in: &pendingInputRestores)
            onPersistPending(pendingInputRestores)
        }
    }

    static func hasIncompleteInputRestore(
        uuid: String,
        pendingInputRestores: [PendingInputRestore],
        inFlightInputRestores: Set<String>
    ) -> Bool {
        inFlightInputRestores.contains(uuid) || pendingInputRestores.contains { $0.uuid == uuid }
    }

    /// Single-file atomic persistence store (`display-reconnect-state.json`) owned by
    /// `PhysicalDisplayToggleService` (R3-5 / R4-5).
    /// Persists BOTH `pendingInputRestores` and `disconnected` together in ONE atomic file
    /// (`write` + `F_FULLFSYNC`/`fsync` + `rename` + parent dir sync), with first-load backward
    /// compatibility reading legacy `UserDefaults` keys.
    struct PersistenceStore {
        static var defaultStateFileURL: URL {
            FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/Crisper/display-reconnect-state.json")
        }

        let stateFileURL: URL
        let userDefaults: UserDefaults
        let desiredKey: String
        let pendingInputRestoresKey: String

        init(
            stateFileURL: URL = PersistenceStore.defaultStateFileURL,
            userDefaults: UserDefaults = .standard,
            desiredKey: String = "crisp.PhysicalDisconnectedUUIDs",
            pendingInputRestoresKey: String = "crisp.PhysicalPendingInputRestores"
        ) {
            self.stateFileURL = stateFileURL
            self.userDefaults = userDefaults
            self.desiredKey = desiredKey
            self.pendingInputRestoresKey = pendingInputRestoresKey
        }

        /// Loads BOTH `pendingInputRestores` and `disconnected` from the single atomic state file,
        /// falling back to legacy `UserDefaults` keys on first upgrade when the file does not exist yet.
        func loadSnapshot<Record: Codable>(
            as recordType: Record.Type
        ) -> (pending: [PendingInputRestore], disconnected: [Record]) {
            if let data = try? Data(contentsOf: stateFileURL),
               let decoded = try? JSONDecoder().decode(DisplayReconnectStateEnvelope<Record>.self, from: data) {
                return (decoded.pendingInputRestores, decoded.disconnected)
            }
            let legacyPending: [PendingInputRestore] = {
                guard let data = userDefaults.data(forKey: pendingInputRestoresKey),
                      let decoded = try? JSONDecoder().decode([PendingInputRestore].self, from: data) else {
                    return []
                }
                return decoded
            }()
            let legacyDisconnected: [Record] = {
                guard let data = userDefaults.data(forKey: desiredKey),
                      let decoded = try? JSONDecoder().decode([Record].self, from: data) else {
                    return []
                }
                return decoded
            }()
            return (legacyPending, legacyDisconnected)
        }

        /// Atomically commits BOTH `pending` and `disconnected` in ONE single fsynced file rename (R4-5).
        @discardableResult
        func saveSnapshot<Record: Codable>(
            pending: [PendingInputRestore],
            disconnected: [Record]
        ) -> Bool {
            let envelope = DisplayReconnectStateEnvelope(pendingInputRestores: pending, disconnected: disconnected)
            guard let data = try? JSONEncoder().encode(envelope) else { return false }
            return Self.writeAtomically(data, to: stateFileURL)
        }

        @discardableResult
        func persistReconnectTransition<Record: Codable>(
            pending: [PendingInputRestore],
            disconnected: [Record]
        ) -> Bool {
            saveSnapshot(pending: pending, disconnected: disconnected)
        }

        func loadPending() -> [PendingInputRestore] {
            loadSnapshot(as: EmptyDisconnectedRecord.self).pending
        }

        func loadDisconnected<Record: Codable>(as type: [Record].Type) -> [Record] {
            loadSnapshot(as: Record.self).disconnected
        }

        private static func writeAtomically(_ data: Data, to targetURL: URL) -> Bool {
            let directory = targetURL.deletingLastPathComponent()
            do {
                try FileManager.default.createDirectory(
                    at: directory,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } catch {
                return false
            }
            let tmpPath = directory
                .appendingPathComponent(".\(targetURL.lastPathComponent).\(UUID().uuidString).tmp")
                .path
            let fd = Darwin.open(tmpPath, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, S_IRUSR | S_IWUSR)
            guard fd >= 0 else { return false }
            let wrote = writeAll(data, to: fd)
            let synced = wrote && syncFD(fd)
            let closed = (Darwin.close(fd) == 0)
            guard wrote, synced, closed else {
                _ = Darwin.unlink(tmpPath)
                return false
            }
            guard Darwin.rename(tmpPath, targetURL.path) == 0 else {
                _ = Darwin.unlink(tmpPath)
                return false
            }
            let dirFD = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard dirFD >= 0 else { return false }
            let dirSynced = syncFD(dirFD)
            Darwin.close(dirFD)
            return dirSynced
        }

        private static func writeAll(_ data: Data, to fd: Int32) -> Bool {
            data.withUnsafeBytes { raw in
                guard var base = raw.baseAddress else { return true }
                var remaining = raw.count
                while remaining > 0 {
                    let count = Darwin.write(fd, base, remaining)
                    if count > 0 {
                        base = base.advanced(by: count)
                        remaining -= count
                    } else if count < 0 && errno == EINTR {
                        continue
                    } else {
                        return false
                    }
                }
                return true
            }
        }

        private static func syncFD(_ fd: Int32) -> Bool {
            Darwin.fcntl(fd, F_FULLFSYNC) == 0 || Darwin.fsync(fd) == 0
        }
    }

    struct ReconnectStartOutcome<Record> {
        let saved: Bool
        let pending: [PendingInputRestore]
        let inFlight: Set<String>
        let disconnected: [Record]
    }

    /// Production state-transition helper shared by `PhysicalDisplayToggleService` and tests (R3-5 / R4-5 / R5-5).
    /// Computes updated snapshots in local buffers and checks `persistTransition`'s Bool result:
    /// if persistence fails, returns original state unchanged and `saved: false` (never swallows failure).
    static func applyReconnectInputRestoreStart<Record>(
        uuid: String,
        name: String,
        returnInput: UInt16,
        currentPending: [PendingInputRestore],
        currentInFlight: Set<String>,
        currentDisconnected: [Record],
        recordUUID: (Record) -> String,
        persistTransition: (_ pending: [PendingInputRestore], _ disconnected: [Record]) -> Bool
    ) -> ReconnectStartOutcome<Record> {
        var nextPending = currentPending
        recordPendingInputRestore(
            PendingInputRestore(uuid: uuid, name: name, returnInput: returnInput),
            in: &nextPending
        )
        var nextInFlight = currentInFlight
        nextInFlight.insert(uuid)
        let nextDisconnected = currentDisconnected.filter { recordUUID($0) != uuid }
        guard persistTransition(nextPending, nextDisconnected) else {
            return ReconnectStartOutcome(
                saved: false,
                pending: currentPending,
                inFlight: currentInFlight,
                disconnected: currentDisconnected
            )
        }
        return ReconnectStartOutcome(
            saved: true,
            pending: nextPending,
            inFlight: nextInFlight,
            disconnected: nextDisconnected
        )
    }

    struct QuitRescueTarget: Sendable {
        let uuid: String
        let name: String
        let reconnectRequested: Bool?
        let returnInput: UInt16?
    }

    /// R4-5 / R5-5: Removes a quit-rescued record from `disconnected` (preserving pending input restore
    /// if `reconnectRequested == true && returnInput != nil`) ONLY when `persistSnapshot` returns `true`.
    /// On write failure, preserves original `pending` and `disconnected` and returns `saved: false`.
    static func applyQuitRescueRemoval<Record>(
        target: QuitRescueTarget,
        currentPending: [PendingInputRestore],
        currentDisconnected: [Record],
        recordUUID: (Record) -> String,
        persistSnapshot: (_ pending: [PendingInputRestore], _ disconnected: [Record]) -> Bool
    ) -> (saved: Bool, pending: [PendingInputRestore], disconnected: [Record]) {
        var nextPending = currentPending
        if target.reconnectRequested == true, let returnInput = target.returnInput {
            recordPendingInputRestore(
                PendingInputRestore(uuid: target.uuid, name: target.name, returnInput: returnInput),
                in: &nextPending
            )
        }
        let nextDisconnected = currentDisconnected.filter { recordUUID($0) != target.uuid }
        guard persistSnapshot(nextPending, nextDisconnected) else {
            return (false, currentPending, currentDisconnected)
        }
        return (true, nextPending, nextDisconnected)
    }

    /// R6-3: Removes `uuid` from `disconnected` for an ordinary reconnect (no `returnInput`) ONLY
    /// when `persistTransition` succeeds (`true`). Preserves `currentDisconnected` on failure.
    static func applyPlainReconnectCompletion<Record>(
        uuid: String,
        currentPending: [PendingInputRestore],
        currentDisconnected: [Record],
        recordUUID: (Record) -> String,
        persistTransition: (_ pending: [PendingInputRestore], _ disconnected: [Record]) -> Bool
    ) -> (saved: Bool, disconnected: [Record]) {
        let nextDisconnected = currentDisconnected.filter { recordUUID($0) != uuid }
        guard persistTransition(currentPending, nextDisconnected) else {
            return (false, currentDisconnected)
        }
        return (true, nextDisconnected)
    }

    static func applyInputRestoreFinish(
        uuid: String,
        succeeded: Bool,
        currentPending: [PendingInputRestore],
        currentInFlight: Set<String>,
        savePending: ([PendingInputRestore]) -> Bool
    ) -> (saved: Bool, pending: [PendingInputRestore], inFlight: Set<String>) {
        var nextPending = currentPending
        var nextInFlight = currentInFlight
        nextInFlight.remove(uuid)
        if succeeded {
            clearPendingInputRestore(uuid: uuid, in: &nextPending)
            guard savePending(nextPending) else {
                return (false, currentPending, nextInFlight)
            }
        }
        return (true, nextPending, nextInFlight)
    }

    static func decodePendingSoftReconnects(data: Data?, legacyUUIDs: [String]?) -> [PendingSoftReconnect] {
        if let data, let decoded = try? JSONDecoder().decode([PendingSoftReconnect].self, from: data) {
            return decoded
        }
        return (legacyUUIDs ?? []).map { PendingSoftReconnect(uuid: $0, displayID: nil) }
    }

    static func matchesProductName(_ displayName: String, productName: String) -> Bool {
        displayName == productName || displayName.hasPrefix(productName + " (")
    }

    /// Dual disconnected identical monitors with no serial/location (or legacy records without
    /// hardwareIdentity) mutually exclude each other in peer checks; keep them reconnectable
    /// whenever more matching panels are physically attached than are already online.
    static func hasUnclaimedIdenticalAttachment(
        recordName: String,
        savedIdentity: DDCServiceMatcher.Identity?,
        attached: [(name: String?, identity: DDCServiceMatcher.Identity?)],
        onlinePeers: [(name: String, identity: DDCServiceMatcher.Identity)]
    ) -> Bool {
        if let saved = savedIdentity {
            guard saved.serial == 0 else { return false }
            let matching = attached.compactMap(\.identity).filter {
                $0.vendor == saved.vendor && $0.product == saved.product && $0.serial == 0
            }
            guard !matching.isEmpty,
                  saved.location == nil || matching.contains(where: { $0.location == nil })
            else { return false }
            let onlineSameModel = onlinePeers.filter {
                $0.identity.vendor == saved.vendor && $0.identity.product == saved.product
            }.count
            return matching.count > onlineSameModel
        }
        let matchingNames = Set(attached.compactMap(\.name).filter { matchesProductName(recordName, productName: $0) })
        guard !matchingNames.isEmpty else { return false }
        let attachedCount = attached.filter { $0.name.map(matchingNames.contains) ?? false }.count
        let onlineCount = onlinePeers.filter { peer in
            matchingNames.contains { matchesProductName(peer.name, productName: $0) }
        }.count
        return attachedCount > onlineCount
    }

    /// When a newly disconnected (or re-applied) record claims `claimedDisplayID`, zero out
    /// the stale `displayID` on any other record with a different UUID so it cannot poison
    /// future reconnects on the same reassigned numeric ID, while preserving its UUID and
    /// hardware identity.
    static func clearConflictingDisplayIDs<Record>(
        in records: inout [Record],
        claimedDisplayID: CGDirectDisplayID,
        claimingUUID: String,
        uuid: (Record) -> String,
        displayID: WritableKeyPath<Record, CGDirectDisplayID>
    ) {
        guard claimedDisplayID != kCGNullDirectDisplay else { return }
        for idx in records.indices
            where uuid(records[idx]) != claimingUUID && records[idx][keyPath: displayID] == claimedDisplayID {
            records[idx][keyPath: displayID] = kCGNullDirectDisplay
        }
    }

    /// Tries candidate display IDs in priority order, falling through only on errors where
    /// `shouldFallback` returns `true` (e.g. `CGError` such as `1001` on a stale offline slot).
    static func enableFirstReachable<Failure: Error>(
        candidates: [CGDirectDisplayID],
        isolation: isolated (any Actor)? = #isolation,
        attempt: (CGDirectDisplayID) async -> Result<Void, Failure>,
        shouldFallback: (Failure) -> Bool
    ) async -> (id: CGDirectDisplayID, result: Result<Void, Failure>)? {
        var lastAttempt: (CGDirectDisplayID, Result<Void, Failure>)?
        for candidateID in candidates {
            let result = await attempt(candidateID)
            switch result {
            case .success:
                return (candidateID, .success(()))
            case .failure(let error):
                lastAttempt = (candidateID, .failure(error))
                guard shouldFallback(error) else { return lastAttempt }
            }
        }
        return lastAttempt
    }

    private static let headlessFallbackVendor: UInt32 = 0x756E_6B6E  // 'unkn'
    private static let headlessFallbackModel: UInt32 = 0x7669_7274   // 'virt'

    static func sanitizedHardwareIdentity(
        vendor: UInt32,
        product: UInt32,
        serial: UInt32
    ) -> DDCServiceMatcher.Identity? {
        guard vendor != 0, product != 0 else { return nil }
        guard !(vendor == headlessFallbackVendor && product == headlessFallbackModel) else { return nil }
        return DDCServiceMatcher.Identity(vendor: vendor, product: product, serial: serial)
    }

    private static func hasValidHardwareIdentity(_ identity: DDCServiceMatcher.Identity?) -> Bool {
        guard let identity else { return false }
        return identity.vendor != 0 && identity.product != 0
    }

    private static func hardwareMatches(
        saved: DDCServiceMatcher.Identity,
        candidate: DDCServiceMatcher.Identity
    ) -> Bool {
        guard saved.vendor == candidate.vendor, saved.product == candidate.product else {
            return false
        }
        if saved.serial != 0, candidate.serial != 0, saved.serial != candidate.serial {
            return false
        }
        return true
    }

    private static func orderedUniqueIDs(
        _ ids: [CGDirectDisplayID],
        preferring preferredID: CGDirectDisplayID
    ) -> [CGDirectDisplayID] {
        var result: [CGDirectDisplayID] = []
        var seen = Set<CGDirectDisplayID>()
        if preferredID != kCGNullDirectDisplay, ids.contains(preferredID) {
            result.append(preferredID)
            seen.insert(preferredID)
        }
        for id in ids where id != kCGNullDirectDisplay && seen.insert(id).inserted {
            result.append(id)
        }
        return result
    }

    static func resolveTargetCandidates(
        record: TargetQuery,
        enumerated: [EnumeratedDisplay],
        onlineIDs: Set<CGDirectDisplayID>,
        otherDisconnectedIDs: Set<CGDirectDisplayID>,
        rescuingBlackout: Bool,
        screensAsleep: Bool,
        activeDisplayCount: Int
    ) -> [CGDirectDisplayID] {
        // Priority 1: exact match on a non-nil CoreGraphics UUID.
        if let matched = enumerated.first(where: { $0.cgUUID == record.uuid }) {
            return [matched.id]
        }
        if rescuingBlackout {
            guard !screensAsleep, activeDisplayCount == 0 else { return [] }
        }
        // Priority 2: offline enumerated entries matching the record's hardware identity
        // (vendor/product, prioritizing exact serial match and ordering record.displayID first).
        if let saved = record.hardwareIdentity, hasValidHardwareIdentity(saved) {
            let offlineMatches = enumerated.filter { entry in
                guard !onlineIDs.contains(entry.id),
                      entry.cgUUID == nil || entry.cgUUID == record.uuid,
                      let candidate = entry.hardwareIdentity,
                      hasValidHardwareIdentity(candidate)
                else { return false }
                return hardwareMatches(saved: saved, candidate: candidate)
            }
            if !offlineMatches.isEmpty {
                let exactSerial = saved.serial != 0
                    ? offlineMatches.filter { $0.hardwareIdentity?.serial == saved.serial }.map(\.id)
                    : []
                let allMatchIDs = offlineMatches.map(\.id)
                let prioritized: [CGDirectDisplayID]
                if exactSerial.isEmpty {
                    prioritized = orderedUniqueIDs(allMatchIDs, preferring: record.displayID)
                } else {
                    let primary = orderedUniqueIDs(exactSerial, preferring: record.displayID)
                    let primarySet = Set(primary)
                    let secondary = orderedUniqueIDs(allMatchIDs, preferring: record.displayID)
                        .filter { !primarySet.contains($0) }
                    prioritized = primary + secondary
                }
                if !prioritized.isEmpty {
                    return prioritized
                }
            }
        }
        // Priority 3: fallback to record.displayID when no hardware match applies.
        guard record.displayID != kCGNullDirectDisplay,
              !onlineIDs.contains(record.displayID),
              !otherDisconnectedIDs.contains(record.displayID)
        else { return [] }
        if let entry = enumerated.first(where: { $0.id == record.displayID }) {
            guard entry.cgUUID == nil || entry.cgUUID == record.uuid else { return [] }
            if let saved = record.hardwareIdentity, hasValidHardwareIdentity(saved),
               let candidate = entry.hardwareIdentity, hasValidHardwareIdentity(candidate),
               !hardwareMatches(saved: saved, candidate: candidate) {
                return []
            }
            return [record.displayID]
        }
        // In the placeholder-display blackout state, SLSGetDisplayList omits still-attached
        // disabled IDs even though SLSConfigureDisplayEnabled still honors recordDisplayID.
        return rescuingBlackout ? [record.displayID] : []
    }

    static func resolveTargetID(
        recordDisplayID: CGDirectDisplayID,
        recordUUID: String,
        enumerated: [EnumeratedDisplay],
        onlineIDs: Set<CGDirectDisplayID>,
        otherDisconnectedIDs: Set<CGDirectDisplayID>,
        rescuingBlackout: Bool,
        screensAsleep: Bool,
        activeDisplayCount: Int
    ) -> CGDirectDisplayID? {
        resolveTargetCandidates(
            record: TargetQuery(displayID: recordDisplayID, uuid: recordUUID),
            enumerated: enumerated,
            onlineIDs: onlineIDs,
            otherDisconnectedIDs: otherDisconnectedIDs,
            rescuingBlackout: rescuingBlackout,
            screensAsleep: screensAsleep,
            activeDisplayCount: activeDisplayCount
        ).first
    }

    static func resolveStrandedSoftReconnectID(
        markedUUID: String,
        savedDisplayID: CGDirectDisplayID?,
        enumerated: [EnumeratedDisplay],
        onlineIDs: Set<CGDirectDisplayID>
    ) -> CGDirectDisplayID? {
        if let matched = enumerated.first(where: { $0.cgUUID == markedUUID }) {
            return matched.id
        }
        guard let savedDisplayID,
              savedDisplayID != kCGNullDirectDisplay,
              !onlineIDs.contains(savedDisplayID),
              let entry = enumerated.first(where: { $0.id == savedDisplayID }),
              entry.cgUUID == nil || entry.cgUUID == markedUUID
        else { return nil }
        return savedDisplayID
    }

    /// R7-3: Pure policy deciding whether a persisted stranded `softReconnect` marker may be
    /// cleared during ordinary recovery. Refuses to clear while termination is being evaluated,
    /// during empty/placeholder enumeration, or by stale `displayID` alone — requires live
    /// physical UUID online confirmation.
    static func shouldClearStrandedSoftReconnectMarker(
        markedUUID: String,
        onlinePhysicalUUIDs: Set<String>,
        isEvaluatingTermination: Bool
    ) -> Bool {
        guard !isEvaluatingTermination else { return false }
        return onlinePhysicalUUIDs.contains(markedUUID)
    }
}
