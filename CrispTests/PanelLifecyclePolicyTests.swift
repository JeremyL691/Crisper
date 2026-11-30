import CoreGraphics
import XCTest

final class PanelLifecyclePolicyTests: XCTestCase {
    private let singleExternal = PanelScreenMetrics(
        displayID: 3,
        uuid: "UUID-EXT-3",
        frame: CGRect(x: 0, y: 0, width: 2048, height: 1152),
        visibleFrame: CGRect(x: 0, y: 0, width: 2048, height: 1124),
        menuBarThickness: 28
    )

    private let singleFullscreen = PanelScreenMetrics(
        displayID: 3,
        uuid: "UUID-EXT-3",
        frame: CGRect(x: 0, y: 0, width: 2048, height: 1152),
        visibleFrame: CGRect(x: 0, y: 0, width: 2048, height: 1152),
        menuBarThickness: 28
    )

    private let secondaryDisplay = PanelScreenMetrics(
        displayID: 7,
        uuid: "UUID-EXT-7",
        frame: CGRect(x: 2048, y: 0, width: 1512, height: 982),
        visibleFrame: CGRect(x: 2048, y: 0, width: 1512, height: 945),
        menuBarThickness: 37
    )

    // MARK: - PanelAnchorGeometry

    func testSingleScreenStandardAnchorUsesVisibleFrameMenuBarOnMacOS27() {
        let btnFrame = CGRect(x: 1719, y: 1121, width: 44, height: 31)
        let result = PanelAnchorGeometry.resolve(PanelAnchorInput(
            buttonFrame: btnFrame,
            buttonScreenIndex: 0,
            screens: [singleExternal],
            mainScreenIndex: 0,
            mouseLocation: CGPoint(x: 1741, y: 1138),
            preferOriginUUID: nil,
            panelWidth: 348,
            isMacOS27OrLater: true
        ))

        XCTAssertEqual(result?.displayID, 3)
        XCTAssertEqual(result?.x ?? -1, 1567, accuracy: 0.01)
        XCTAssertEqual(result?.topY ?? -1, 1123, accuracy: 0.01)
        XCTAssertEqual(result?.maxContentHeight ?? -1, 1123 * 0.8, accuracy: 0.01)
    }

    func testOverflowParkedButtonAtNegativeYFallsBackOntoScreen() {
        let parkedButton = CGRect(x: 1719, y: -33, width: 44, height: 24)
        let result = PanelAnchorGeometry.resolve(PanelAnchorInput(
            buttonFrame: parkedButton,
            buttonScreenIndex: 0,
            screens: [singleFullscreen],
            mainScreenIndex: 0,
            mouseLocation: CGPoint(x: 1740, y: 1140),
            preferOriginUUID: nil,
            panelWidth: 348,
            isMacOS27OrLater: true
        ))

        XCTAssertEqual(result?.displayID, 3)
        XCTAssertEqual(result?.topY ?? -1, 1152 - 28 - 1, accuracy: 0.01)
        XCTAssertEqual(result?.x ?? -1, 1566, accuracy: 0.01)
    }

    func testStaleButtonFrameFromDisconnectedMonitorClampsOntoSingleScreen() {
        let staleButton = CGRect(x: -1200, y: 970, width: 44, height: 24)
        let result = PanelAnchorGeometry.resolve(PanelAnchorInput(
            buttonFrame: staleButton,
            buttonScreenIndex: nil,
            screens: [singleExternal],
            mainScreenIndex: 0,
            mouseLocation: nil,
            preferOriginUUID: nil,
            panelWidth: 348,
            isMacOS27OrLater: true
        ))

        XCTAssertEqual(result?.displayID, 3)
        XCTAssertEqual(result?.topY ?? -1, 1123, accuracy: 0.01)
        XCTAssertEqual(result?.x ?? -1, 2048 - 348 - 8, accuracy: 0.01)
    }

    func testMissingButtonWindowFallsBackToMouseScreenAndMenuBarBottom() {
        let result = PanelAnchorGeometry.resolve(PanelAnchorInput(
            buttonFrame: nil,
            buttonScreenIndex: nil,
            screens: [singleExternal, secondaryDisplay],
            mainScreenIndex: 0,
            mouseLocation: CGPoint(x: 3400, y: 960),
            preferOriginUUID: nil,
            panelWidth: 348,
            isMacOS27OrLater: true
        ))

        XCTAssertEqual(result?.displayID, 7)
        XCTAssertEqual(result?.topY ?? -1, 944, accuracy: 0.01)
        XCTAssertEqual(result?.x ?? -1, 2048 + 1512 - 348 - 8, accuracy: 0.01)
    }

    func testPreferOriginMirrorsRightEdgeOffsetAcrossDisplays() {
        let btnFrame = CGRect(x: 1800, y: 1121, width: 44, height: 31)
        let result = PanelAnchorGeometry.resolve(PanelAnchorInput(
            buttonFrame: btnFrame,
            buttonScreenIndex: 0,
            screens: [singleExternal, secondaryDisplay],
            mainScreenIndex: 0,
            mouseLocation: nil,
            preferOriginUUID: "UUID-EXT-7",
            panelWidth: 348,
            isMacOS27OrLater: true
        ))

        let expectedAnchorMidX: CGFloat = (2048 + 1512) - (2048 - 1822)
        let expectedX = min(max(expectedAnchorMidX - 174, 2048 + 8), 2048 + 1512 - 348 - 8)
        XCTAssertEqual(result?.displayID, 7)
        XCTAssertEqual(result?.x ?? -1, expectedX, accuracy: 0.01)
        XCTAssertEqual(result?.topY ?? -1, 944, accuracy: 0.01)
    }

    func testEmptyScreensReturnsNil() {
        let result = PanelAnchorGeometry.resolve(PanelAnchorInput(
            buttonFrame: CGRect(x: 100, y: 100, width: 40, height: 24),
            buttonScreenIndex: 0,
            screens: [],
            mainScreenIndex: nil,
            mouseLocation: nil,
            preferOriginUUID: nil,
            panelWidth: 348,
            isMacOS27OrLater: true
        ))
        XCTAssertNil(result)
    }

    // MARK: - PanelLifecycleState

    func testFreshOpenOrdersInAndCloseFinalizesOnlyForMatchingGeneration() {
        var state = PanelLifecycleState()

        let show1 = state.beginShow(windowVisible: false)
        XCTAssertTrue(state.isShown)
        XCTAssertTrue(show1.needsOrderIn)
        XCTAssertEqual(show1.appearDuration, PanelLifecycleState.freshOpenFadeDuration)

        let close1 = state.beginClose(animated: true)
        XCTAssertNotNil(close1)
        XCTAssertFalse(state.isShown)
        XCTAssertEqual(close1?.orderOutImmediately, false)
        XCTAssertTrue(state.shouldFinalizeClose(generation: close1!.generation))

        // Reopen mid-fade while window is still visible: skips fresh order-in and invalidates close1.
        let show2 = state.beginShow(windowVisible: true)
        XCTAssertFalse(show2.needsOrderIn)
        XCTAssertEqual(show2.appearDuration, PanelLifecycleState.midFadeReopenDuration)
        XCTAssertFalse(state.shouldFinalizeClose(generation: close1!.generation))

        // Close again: stale close1 completion must STILL not order out close2's fade.
        let close2 = state.beginClose(animated: true)
        XCTAssertNotNil(close2)
        XCTAssertFalse(state.shouldFinalizeClose(generation: close1!.generation))
        XCTAssertTrue(state.shouldFinalizeClose(generation: close2!.generation))
    }

    func testDesyncWhereShownFlagIsTrueButWindowNotVisibleOpensOnFirstClick() {
        var state = PanelLifecycleState()
        _ = state.beginShow(windowVisible: false)

        // Window externally ordered out / invisible: toggle must recover and open instead of eating the click.
        XCTAssertEqual(state.handleToggle(windowVisible: false, usesSession: false), .showDirectly)
        XCTAssertFalse(state.isShown)

        _ = state.beginShow(windowVisible: false)
        XCTAssertEqual(state.handleSessionDidBegin(windowVisible: false), .show)
        XCTAssertFalse(state.isShown)
    }

    func testExpandedInterfaceSessionFallbackOpensIfDelegateNeverFires() {
        var state = PanelLifecycleState()
        let action = state.handleToggle(windowVisible: false, usesSession: true)
        guard case let .requestSession(generation) = action else {
            return XCTFail("Expected .requestSession")
        }

        XCTAssertTrue(state.shouldFallbackOpen(forSessionGeneration: generation, hasActiveSession: false))
        // Fallback is one-shot.
        XCTAssertFalse(state.shouldFallbackOpen(forSessionGeneration: generation, hasActiveSession: false))
    }

    func testExpandedInterfaceSessionFallbackCancelledWhenSessionBegins() {
        var state = PanelLifecycleState()
        let action = state.handleToggle(windowVisible: false, usesSession: true)
        guard case let .requestSession(generation) = action else {
            return XCTFail("Expected .requestSession")
        }

        XCTAssertEqual(state.handleSessionDidBegin(windowVisible: false), .show)
        XCTAssertFalse(state.shouldFallbackOpen(forSessionGeneration: generation, hasActiveSession: true))
    }

    func testDisplayReconfigSleepAndWakeActions() {
        var state = PanelLifecycleState()

        // Closed and ordered out: completely immune, no-op.
        XCTAssertEqual(state.handleDisplayReconfiguration(windowVisible: false), .none)
        XCTAssertEqual(state.handleSleep(windowVisible: false), .none)
        XCTAssertEqual(state.handleWake(windowVisible: false), .none)

        // Closed mid-fade (still visible): order out lingering window immediately.
        XCTAssertEqual(state.handleDisplayReconfiguration(windowVisible: true), .orderOutLingeringWindow)
        XCTAssertEqual(state.handleSleep(windowVisible: true), .orderOutLingeringWindow)
        XCTAssertEqual(state.handleWake(windowVisible: true), .orderOutLingeringWindow)

        // Open during display hotplug / Smart Dummy teardown / sleep / wake:
        _ = state.beginShow(windowVisible: false)
        XCTAssertEqual(state.handleDisplayReconfiguration(windowVisible: true), .renewOpenSurface)
        XCTAssertEqual(state.handleSleep(windowVisible: true), .closeImmediately)
        XCTAssertEqual(state.handleWake(windowVisible: true), .renewOpenSurface)

        let immediateClose = state.beginClose(animated: false)
        XCTAssertEqual(immediateClose?.orderOutImmediately, true)
        XCTAssertEqual(immediateClose?.fadeDuration, 0)
    }
}
