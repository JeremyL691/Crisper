import CoreGraphics
import XCTest

final class PhysicalDisplayReconnectPolicyTests: XCTestCase {
    private typealias Enumerated = PhysicalDisplayReconnectPolicy.EnumeratedDisplay

    // MARK: - resolveTargetID

    func testMatchesByCoreGraphicsUUIDFirstEvenWhenDisplayIDChanged() {
        let target = PhysicalDisplayReconnectPolicy.resolveTargetID(
            recordDisplayID: 5,
            recordUUID: "UUID-A",
            enumerated: [
                Enumerated(id: 1, cgUUID: "UUID-BUILTIN"),
                Enumerated(id: 9, cgUUID: "UUID-A")
            ],
            onlineIDs: [1],
            otherDisconnectedIDs: [],
            rescuingBlackout: false,
            screensAsleep: false,
            activeDisplayCount: 1
        )
        XCTAssertEqual(target, 9)
    }

    func testUserReconnectFallsBackToSavedIDWhenDisabledDisplayHasNilUUID() {
        let target = PhysicalDisplayReconnectPolicy.resolveTargetID(
            recordDisplayID: 5,
            recordUUID: "UUID-A",
            enumerated: [
                Enumerated(id: 1, cgUUID: "UUID-BUILTIN"),
                Enumerated(id: 5, cgUUID: nil)
            ],
            onlineIDs: [1],
            otherDisconnectedIDs: [],
            rescuingBlackout: false,
            screensAsleep: false,
            activeDisplayCount: 1
        )
        XCTAssertEqual(target, 5)
    }

    func testUserReconnectRejectsAbsentSavedIDWhenDisplayIsUnplugged() {
        let target = PhysicalDisplayReconnectPolicy.resolveTargetID(
            recordDisplayID: 5,
            recordUUID: "UUID-A",
            enumerated: [
                Enumerated(id: 1, cgUUID: "UUID-BUILTIN")
            ],
            onlineIDs: [1],
            otherDisconnectedIDs: [],
            rescuingBlackout: false,
            screensAsleep: false,
            activeDisplayCount: 1
        )
        XCTAssertNil(target)
    }

    func testBlackoutRescueFallsBackWhenEnumeratedWithNilUUID() {
        // e.g. open-lid built-in rescue while Smart Dummy keeps WindowServer out of placeholder collapse
        let target = PhysicalDisplayReconnectPolicy.resolveTargetID(
            recordDisplayID: 1,
            recordUUID: "UUID-BUILTIN",
            enumerated: [
                Enumerated(id: 2, cgUUID: "UUID-SMART-DUMMY"),
                Enumerated(id: 1, cgUUID: nil)
            ],
            onlineIDs: [2],
            otherDisconnectedIDs: [],
            rescuingBlackout: true,
            screensAsleep: false,
            activeDisplayCount: 0
        )
        XCTAssertEqual(target, 1)
    }

    func testBlackoutRescueFallsBackWhenSLSCollapsedToPlaceholder() {
        let target = PhysicalDisplayReconnectPolicy.resolveTargetID(
            recordDisplayID: 1,
            recordUUID: "UUID-BUILTIN",
            enumerated: [
                Enumerated(id: 99, cgUUID: nil)
            ],
            onlineIDs: [],
            otherDisconnectedIDs: [],
            rescuingBlackout: true,
            screensAsleep: false,
            activeDisplayCount: 0
        )
        XCTAssertEqual(target, 1)
    }

    func testBlackoutRescueStandsDownWhenScreensAsleepOrActiveDisplayPresent() {
        let asleep = PhysicalDisplayReconnectPolicy.resolveTargetID(
            recordDisplayID: 1,
            recordUUID: "UUID-BUILTIN",
            enumerated: [Enumerated(id: 1, cgUUID: nil)],
            onlineIDs: [],
            otherDisconnectedIDs: [],
            rescuingBlackout: true,
            screensAsleep: true,
            activeDisplayCount: 0
        )
        XCTAssertNil(asleep)

        let active = PhysicalDisplayReconnectPolicy.resolveTargetID(
            recordDisplayID: 1,
            recordUUID: "UUID-BUILTIN",
            enumerated: [Enumerated(id: 1, cgUUID: nil)],
            onlineIDs: [2],
            otherDisconnectedIDs: [],
            rescuingBlackout: true,
            screensAsleep: false,
            activeDisplayCount: 1
        )
        XCTAssertNil(active)
    }

    func testRejectsSavedIDWhenReassignedToOnlineOrOtherDisplay() {
        // Reassigned to an online display
        XCTAssertNil(PhysicalDisplayReconnectPolicy.resolveTargetID(
            recordDisplayID: 5,
            recordUUID: "UUID-A",
            enumerated: [Enumerated(id: 5, cgUUID: nil)],
            onlineIDs: [5],
            otherDisconnectedIDs: [],
            rescuingBlackout: false,
            screensAsleep: false,
            activeDisplayCount: 1
        ))

        // Claimed by another disconnected record
        XCTAssertNil(PhysicalDisplayReconnectPolicy.resolveTargetID(
            recordDisplayID: 5,
            recordUUID: "UUID-A",
            enumerated: [Enumerated(id: 5, cgUUID: nil)],
            onlineIDs: [1],
            otherDisconnectedIDs: [5],
            rescuingBlackout: false,
            screensAsleep: false,
            activeDisplayCount: 1
        ))

        // Enumerated with a different non-nil CoreGraphics UUID
        XCTAssertNil(PhysicalDisplayReconnectPolicy.resolveTargetID(
            recordDisplayID: 5,
            recordUUID: "UUID-A",
            enumerated: [Enumerated(id: 5, cgUUID: "UUID-OTHER")],
            onlineIDs: [1],
            otherDisconnectedIDs: [],
            rescuingBlackout: false,
            screensAsleep: false,
            activeDisplayCount: 1
        ))

        // Null display ID
        XCTAssertNil(PhysicalDisplayReconnectPolicy.resolveTargetID(
            recordDisplayID: kCGNullDirectDisplay,
            recordUUID: "UUID-A",
            enumerated: [],
            onlineIDs: [],
            otherDisconnectedIDs: [],
            rescuingBlackout: true,
            screensAsleep: false,
            activeDisplayCount: 0
        ))
    }

    // MARK: - resolveStrandedSoftReconnectID

    func testStrandedSoftReconnectMatchesUUIDFirst() {
        let target = PhysicalDisplayReconnectPolicy.resolveStrandedSoftReconnectID(
            markedUUID: "UUID-EXT",
            savedDisplayID: 4,
            enumerated: [
                Enumerated(id: 1, cgUUID: "UUID-BUILTIN"),
                Enumerated(id: 7, cgUUID: "UUID-EXT")
            ],
            onlineIDs: [1]
        )
        XCTAssertEqual(target, 7)
    }

    func testStrandedSoftReconnectFallsBackToSavedIDWhenNilUUID() {
        let target = PhysicalDisplayReconnectPolicy.resolveStrandedSoftReconnectID(
            markedUUID: "UUID-EXT",
            savedDisplayID: 4,
            enumerated: [
                Enumerated(id: 1, cgUUID: "UUID-GUARD"),
                Enumerated(id: 4, cgUUID: nil)
            ],
            onlineIDs: [1]
        )
        XCTAssertEqual(target, 4)
    }

    func testStrandedSoftReconnectRejectsUnpluggedOnlineOrForeignID() {
        // Physically unplugged (absent from SLSGetDisplayList)
        XCTAssertNil(PhysicalDisplayReconnectPolicy.resolveStrandedSoftReconnectID(
            markedUUID: "UUID-EXT",
            savedDisplayID: 4,
            enumerated: [Enumerated(id: 1, cgUUID: "UUID-GUARD")],
            onlineIDs: [1]
        ))

        // Reassigned to another online display
        XCTAssertNil(PhysicalDisplayReconnectPolicy.resolveStrandedSoftReconnectID(
            markedUUID: "UUID-EXT",
            savedDisplayID: 4,
            enumerated: [Enumerated(id: 4, cgUUID: nil)],
            onlineIDs: [4]
        ))

        // Enumerated with a different non-nil UUID
        XCTAssertNil(PhysicalDisplayReconnectPolicy.resolveStrandedSoftReconnectID(
            markedUUID: "UUID-EXT",
            savedDisplayID: 4,
            enumerated: [Enumerated(id: 4, cgUUID: "UUID-OTHER")],
            onlineIDs: []
        ))

        // Legacy marker without savedDisplayID cannot guess
        XCTAssertNil(PhysicalDisplayReconnectPolicy.resolveStrandedSoftReconnectID(
            markedUUID: "UUID-EXT",
            savedDisplayID: nil,
            enumerated: [Enumerated(id: 4, cgUUID: nil)],
            onlineIDs: []
        ))
    }

    // MARK: - PendingSoftReconnect decoding & dual identical attachment fallback

    func testDecodePendingSoftReconnectSupportsCurrentAndLegacyFormats() throws {
        let modern = [PhysicalDisplayReconnectPolicy.PendingSoftReconnect(uuid: "UUID-1", displayID: 7)]
        let data = try JSONEncoder().encode(modern)
        XCTAssertEqual(
            PhysicalDisplayReconnectPolicy.decodePendingSoftReconnects(data: data, legacyUUIDs: nil),
            modern
        )
        XCTAssertEqual(
            PhysicalDisplayReconnectPolicy.decodePendingSoftReconnects(data: nil, legacyUUIDs: ["UUID-LEGACY"]),
            [PhysicalDisplayReconnectPolicy.PendingSoftReconnect(uuid: "UUID-LEGACY", displayID: nil)]
        )
    }

    func testUnclaimedIdenticalAttachmentHandlesDualSerialZeroWithoutLocation() {
        let saved = DDCServiceMatcher.Identity(vendor: 1, product: 2, serial: 0, location: nil)
        let attached: [(name: String?, identity: DDCServiceMatcher.Identity?)] = [
            (name: "Monitor", identity: saved),
            (name: "Monitor", identity: saved)
        ]
        // Both disconnected and attached, 0 online -> reconnectable
        XCTAssertTrue(PhysicalDisplayReconnectPolicy.hasUnclaimedIdenticalAttachment(
            recordName: "Monitor", savedIdentity: saved, attached: attached, onlinePeers: []
        ))
        // 1 attached and 1 online -> unplugged peer is hidden
        XCTAssertFalse(PhysicalDisplayReconnectPolicy.hasUnclaimedIdenticalAttachment(
            recordName: "Monitor", savedIdentity: saved,
            attached: [(name: "Monitor", identity: saved)],
            onlinePeers: [(name: "Monitor", identity: saved)]
        ))
        // Located records with distinct non-nil locations are NOT rescued by the nil-location fallback
        let portA = DDCServiceMatcher.Identity(vendor: 1, product: 2, serial: 0, location: "port-a")
        let portB = DDCServiceMatcher.Identity(vendor: 1, product: 2, serial: 0, location: "port-b")
        XCTAssertFalse(PhysicalDisplayReconnectPolicy.hasUnclaimedIdenticalAttachment(
            recordName: "Monitor", savedIdentity: portA,
            attached: [(name: "Monitor", identity: portB)],
            onlinePeers: []
        ))
    }

    // MARK: - hardwareIdentity matching, candidate fallback & stale displayID cleanup

    func testHardwareIdentityResolvesEvenWhenStalePeerRecordHoldsSameDisplayID() {
        // Real-world regression: stale 'DP' record holds displayID=3, newly disconnected 'XG27ACG'
        // also got displayID=3, and disabled XG27ACG reports cgUUID=nil with its real hardwareIdentity.
        let xgIdentity = DDCServiceMatcher.Identity(vendor: 1715, product: 10225, serial: 16_843_009)
        let dpIdentity = DDCServiceMatcher.Identity(vendor: 13_924, product: 5632, serial: 1)

        let xgCandidates = PhysicalDisplayReconnectPolicy.resolveTargetCandidates(
            record: .init(displayID: 3, uuid: "UUID-XG27ACG", hardwareIdentity: xgIdentity),
            enumerated: [
                Enumerated(id: 1, cgUUID: "UUID-BUILTIN"),
                Enumerated(id: 3, cgUUID: nil, hardwareIdentity: xgIdentity)
            ],
            onlineIDs: [1],
            otherDisconnectedIDs: [3],
            rescuingBlackout: false,
            screensAsleep: false,
            activeDisplayCount: 1
        )
        XCTAssertEqual(xgCandidates, [3])

        // Conversely, unplugged DP must NOT hijack offline XG27ACG even when otherDisconnectedIDs is empty.
        let dpCandidates = PhysicalDisplayReconnectPolicy.resolveTargetCandidates(
            record: .init(displayID: 3, uuid: "UUID-DP", hardwareIdentity: dpIdentity),
            enumerated: [
                Enumerated(id: 1, cgUUID: "UUID-BUILTIN"),
                Enumerated(id: 3, cgUUID: nil, hardwareIdentity: xgIdentity)
            ],
            onlineIDs: [1],
            otherDisconnectedIDs: [],
            rescuingBlackout: false,
            screensAsleep: false,
            activeDisplayCount: 1
        )
        XCTAssertEqual(dpCandidates, [])
    }

    func testHardwareIdentityFindsDisplayAfterReplugChangesDisplayID() {
        let xgIdentity = DDCServiceMatcher.Identity(vendor: 1715, product: 10225, serial: 16_843_009)
        let otherIdentity = DDCServiceMatcher.Identity(vendor: 1715, product: 10225, serial: 99_999_999)

        let candidates = PhysicalDisplayReconnectPolicy.resolveTargetCandidates(
            record: .init(displayID: 3, uuid: "UUID-XG27ACG", hardwareIdentity: xgIdentity),
            enumerated: [
                Enumerated(id: 1, cgUUID: "UUID-BUILTIN"),
                Enumerated(id: 4, cgUUID: nil, hardwareIdentity: otherIdentity),
                Enumerated(id: 7, cgUUID: nil, hardwareIdentity: xgIdentity)
            ],
            onlineIDs: [1],
            otherDisconnectedIDs: [],
            rescuingBlackout: false,
            screensAsleep: false,
            activeDisplayCount: 1
        )
        XCTAssertEqual(candidates, [7])
    }

    func testHardwareIdentityOrdersSavedIDFirstAndFallsBackPastCGError1001() async {
        // After replug, SLSGetDisplayList can expose multiple offline slots for the same hardware
        // (e.g. stale id=2 failing with CGError 1001, live disabled id=3 succeeding).
        let xgIdentity = DDCServiceMatcher.Identity(vendor: 1715, product: 10225, serial: 16_843_009)

        // When recordDisplayID=3 is in the matching set, it ranks ahead of id=2 -> [3, 2].
        let orderedSavedFirst = PhysicalDisplayReconnectPolicy.resolveTargetCandidates(
            record: .init(displayID: 3, uuid: "UUID-XG27ACG", hardwareIdentity: xgIdentity),
            enumerated: [
                Enumerated(id: 1, cgUUID: "UUID-BUILTIN"),
                Enumerated(id: 2, cgUUID: nil, hardwareIdentity: xgIdentity),
                Enumerated(id: 3, cgUUID: nil, hardwareIdentity: xgIdentity)
            ],
            onlineIDs: [1],
            otherDisconnectedIDs: [3],
            rescuingBlackout: false,
            screensAsleep: false,
            activeDisplayCount: 1
        )
        XCTAssertEqual(orderedSavedFirst, [3, 2])

        // When recordDisplayID=2 is stale and fails with CGError 1001, fallback tries id=3 and succeeds.
        let orderedStaleFirst = PhysicalDisplayReconnectPolicy.resolveTargetCandidates(
            record: .init(displayID: 2, uuid: "UUID-XG27ACG", hardwareIdentity: xgIdentity),
            enumerated: [
                Enumerated(id: 1, cgUUID: "UUID-BUILTIN"),
                Enumerated(id: 2, cgUUID: nil, hardwareIdentity: xgIdentity),
                Enumerated(id: 3, cgUUID: nil, hardwareIdentity: xgIdentity)
            ],
            onlineIDs: [1],
            otherDisconnectedIDs: [],
            rescuingBlackout: false,
            screensAsleep: false,
            activeDisplayCount: 1
        )
        XCTAssertEqual(orderedStaleFirst, [2, 3])

        enum FakeErr: Error, Equatable { case cgError(Int32); case timedOut }
        var attempted: [CGDirectDisplayID] = []
        let outcome = await PhysicalDisplayReconnectPolicy.enableFirstReachable(
            candidates: orderedStaleFirst,
            attempt: { id in
                attempted.append(id)
                return id == 2 ? .failure(FakeErr.cgError(1001)) : .success(())
            },
            shouldFallback: { if case .cgError = $0 { return true }; return false }
        )
        XCTAssertEqual(attempted, [2, 3])
        XCTAssertEqual(outcome?.id, 3)
        if case .success = outcome?.result {} else {
            XCTFail("Expected fallback candidate 3 to succeed")
        }

        // Timed-out attempt must stop immediately without probing subsequent candidates.
        var attemptedOnTimeout: [CGDirectDisplayID] = []
        let timedOutOutcome = await PhysicalDisplayReconnectPolicy.enableFirstReachable(
            candidates: [2, 3],
            attempt: { id in
                attemptedOnTimeout.append(id)
                return .failure(FakeErr.timedOut)
            },
            shouldFallback: { if case .cgError = $0 { return true }; return false }
        )
        XCTAssertEqual(attemptedOnTimeout, [2])
        XCTAssertEqual(timedOutOutcome?.id, 2)
        if case .failure(.timedOut) = timedOutOutcome?.result {} else {
            XCTFail("Expected timeout to short-circuit without trying candidate 3")
        }
    }

    func testHardwareIdentityIgnoresOnlineAndForeignUUIDEntries() {
        let xgIdentity = DDCServiceMatcher.Identity(vendor: 1715, product: 10225, serial: 16_843_009)
        let candidates = PhysicalDisplayReconnectPolicy.resolveTargetCandidates(
            record: .init(displayID: 3, uuid: "UUID-XG27ACG", hardwareIdentity: xgIdentity),
            enumerated: [
                Enumerated(id: 2, cgUUID: nil, hardwareIdentity: xgIdentity),
                Enumerated(id: 3, cgUUID: "UUID-FOREIGN", hardwareIdentity: xgIdentity)
            ],
            onlineIDs: [2],
            otherDisconnectedIDs: [],
            rescuingBlackout: false,
            screensAsleep: false,
            activeDisplayCount: 1
        )
        XCTAssertEqual(candidates, [])
    }

    func testClearConflictingDisplayIDsZeroesOldPeerAndPreservesIdentity() {
        struct StubRecord: Equatable {
            let uuid: String
            var displayID: CGDirectDisplayID
            let hardwareIdentity: DDCServiceMatcher.Identity?
        }
        let dpIdentity = DDCServiceMatcher.Identity(vendor: 13_924, product: 5632, serial: 1)
        let otherIdentity = DDCServiceMatcher.Identity(vendor: 42, product: 99, serial: 7)
        var records = [
            StubRecord(uuid: "UUID-DP", displayID: 3, hardwareIdentity: dpIdentity),
            StubRecord(uuid: "UUID-OTHER", displayID: 5, hardwareIdentity: otherIdentity)
        ]

        PhysicalDisplayReconnectPolicy.clearConflictingDisplayIDs(
            in: &records,
            claimedDisplayID: 3,
            claimingUUID: "UUID-XG27ACG",
            uuid: \.uuid,
            displayID: \.displayID
        )

        XCTAssertEqual(records[0].uuid, "UUID-DP")
        XCTAssertEqual(records[0].displayID, kCGNullDirectDisplay)
        XCTAssertEqual(records[0].hardwareIdentity, dpIdentity)
        XCTAssertEqual(records[1].displayID, 5)
    }
}
