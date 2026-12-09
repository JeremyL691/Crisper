import CoreGraphics
import Foundation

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
}
