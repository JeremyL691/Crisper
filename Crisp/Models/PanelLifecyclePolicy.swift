import CoreGraphics
import Foundation

/// Pure screen geometry snapshot used to compute a safe on-screen panel anchor
/// without touching AppKit in unit tests.
struct PanelScreenMetrics: Equatable, Sendable {
    let displayID: UInt32
    let uuid: String?
    let frame: CGRect
    let visibleFrame: CGRect
    let menuBarThickness: CGFloat

    var hasVisibleMenuBar: Bool {
        frame.maxY - visibleFrame.maxY > 1
    }

    var menuBarBottomY: CGFloat {
        if hasVisibleMenuBar {
            return visibleFrame.maxY - 1
        }
        return frame.maxY - max(menuBarThickness, 24) - 1
    }
}

struct PanelAnchorInput: Sendable {
    let buttonFrame: CGRect?
    let buttonScreenIndex: Int?
    let screens: [PanelScreenMetrics]
    let mainScreenIndex: Int?
    let mouseLocation: CGPoint?
    let preferOriginUUID: String?
    let panelWidth: CGFloat
    let isMacOS27OrLater: Bool
}

struct PanelAnchorResult: Equatable, Sendable {
    let displayID: UInt32
    let x: CGFloat
    let topY: CGFloat
    let maxContentHeight: CGFloat
}

/// Computes safe on-screen panel coordinates under the status item, guarding
/// against macOS 27 overflow parking (`y = -33`), stale frames from removed
/// monitors, and full-screen Spaces where `visibleFrame == frame`.
enum PanelAnchorGeometry {
    private static let edgePadding: CGFloat = 8
    private static let topMenuBandHeight: CGFloat = 96
    private static let minTopClearance: CGFloat = 200
    private static let minMaxContentHeight: CGFloat = 400
    private static let floorMaxContentHeight: CGFloat = 200
    private static let bottomSafetyMargin: CGFloat = 16

    static func resolve(_ input: PanelAnchorInput) -> PanelAnchorResult? {
        guard !input.screens.isEmpty else { return nil }

        let validButtonScreenIndex = validatedButtonScreenIndex(for: input)
        let baseScreen = resolveBaseScreen(for: input, validButtonScreenIndex: validButtonScreenIndex)

        var targetScreen = baseScreen
        var anchorMidX: CGFloat
        var topY: CGFloat

        if validButtonScreenIndex != nil, let btnFrame = input.buttonFrame {
            anchorMidX = btnFrame.midX
            if baseScreen.hasVisibleMenuBar {
                topY = input.isMacOS27OrLater ? (baseScreen.visibleFrame.maxY - 1) : (btnFrame.minY - 1)
            } else {
                topY = btnFrame.minY - 1
            }
        } else {
            if let mouse = input.mouseLocation, baseScreen.frame.contains(mouse) {
                anchorMidX = mouse.x
            } else {
                anchorMidX = baseScreen.visibleFrame.maxX - input.panelWidth / 2 - edgePadding
            }
            topY = baseScreen.menuBarBottomY
        }

        if let uuid = input.preferOriginUUID,
           let origin = input.screens.first(where: { $0.uuid == uuid }),
           origin.displayID != baseScreen.displayID {
            targetScreen = origin
            anchorMidX = origin.frame.maxX - (baseScreen.frame.maxX - anchorMidX)
            topY = origin.menuBarBottomY
        }

        let vis = targetScreen.visibleFrame
        let minX = vis.minX + edgePadding
        let maxX = vis.maxX - input.panelWidth - edgePadding
        let clampedX = maxX >= minX
            ? min(max(anchorMidX - input.panelWidth / 2, minX), maxX)
            : vis.minX

        let minTopY = vis.minY + min(minTopClearance, max(vis.height, 0))
        let maxTopY = targetScreen.frame.maxY - 1
        let clampedTopY = maxTopY >= minTopY
            ? min(max(topY, minTopY), maxTopY)
            : maxTopY

        let availableDrop = max(0, clampedTopY - vis.minY)
        let preferredCap = max(minMaxContentHeight, availableDrop * 0.8)
        let maxContentHeight = availableDrop > 0
            ? min(preferredCap, max(floorMaxContentHeight, availableDrop - bottomSafetyMargin))
            : minMaxContentHeight

        return PanelAnchorResult(
            displayID: targetScreen.displayID,
            x: clampedX,
            topY: clampedTopY,
            maxContentHeight: maxContentHeight
        )
    }

    private static func validatedButtonScreenIndex(for input: PanelAnchorInput) -> Int? {
        guard let rect = input.buttonFrame,
              rect.width > 0, rect.height > 0,
              rect.minX.isFinite, rect.minY.isFinite,
              rect.width.isFinite, rect.height.isFinite else {
            return nil
        }
        if let idx = input.buttonScreenIndex,
           input.screens.indices.contains(idx),
           isStatusButtonFrame(rect, on: input.screens[idx]) {
            return idx
        }
        return input.screens.firstIndex(where: { isStatusButtonFrame(rect, on: $0) })
    }

    private static func isStatusButtonFrame(_ rect: CGRect, on screen: PanelScreenMetrics) -> Bool {
        guard screen.frame.intersects(rect) else { return false }
        return rect.maxY >= screen.frame.maxY - topMenuBandHeight
    }

    private static func resolveBaseScreen(for input: PanelAnchorInput, validButtonScreenIndex: Int?) -> PanelScreenMetrics {
        if let idx = validButtonScreenIndex {
            return input.screens[idx]
        }
        if let mouse = input.mouseLocation,
           let mouseScreen = input.screens.first(where: { $0.frame.contains(mouse) }) {
            return mouseScreen
        }
        if let mainIdx = input.mainScreenIndex, input.screens.indices.contains(mainIdx) {
            return input.screens[mainIdx]
        }
        return input.screens[0]
    }
}

/// Pure state machine governing `MenuPanel`'s order-in/order-out visibility,
/// fade-completion generation gating, sleep/display-reconfig renewal, and
/// macOS 27 expanded-interface session fallback.
struct PanelLifecycleState: Sendable {
    static let freshOpenFadeDuration: TimeInterval = 0.12
    static let midFadeReopenDuration: TimeInterval = 0.08
    static let closeFadeDuration: TimeInterval = 0.18
    static let sessionFallbackDelay: TimeInterval = 0.20

    enum ToggleAction: Equatable, Sendable {
        case close
        case requestSession(generation: UInt64)
        case showDirectly
    }

    enum SessionBeginAction: Equatable, Sendable {
        case close
        case show
    }

    struct ShowPlan: Equatable, Sendable {
        let generation: UInt64
        let needsOrderIn: Bool
        let appearDuration: TimeInterval
    }

    struct ClosePlan: Equatable, Sendable {
        let generation: UInt64
        let orderOutImmediately: Bool
        let fadeDuration: TimeInterval
    }

    enum EnvironmentAction: Equatable, Sendable {
        case none
        case renewOpenSurface
        case closeImmediately
        case orderOutLingeringWindow
    }

    private(set) var isShown = false
    private(set) var transitionGeneration: UInt64 = 0
    private(set) var pendingSessionRequestGeneration: UInt64? = nil

    mutating func handleToggle(windowVisible: Bool, usesSession: Bool) -> ToggleAction {
        if isShown && windowVisible {
            return .close
        }
        if isShown && !windowVisible {
            isShown = false
        }
        if usesSession {
            transitionGeneration &+= 1
            pendingSessionRequestGeneration = transitionGeneration
            return .requestSession(generation: transitionGeneration)
        }
        return .showDirectly
    }

    mutating func handleSessionDidBegin(windowVisible: Bool) -> SessionBeginAction {
        pendingSessionRequestGeneration = nil
        if isShown && windowVisible {
            return .close
        }
        if isShown && !windowVisible {
            isShown = false
        }
        return .show
    }

    mutating func shouldFallbackOpen(forSessionGeneration generation: UInt64, hasActiveSession: Bool) -> Bool {
        guard pendingSessionRequestGeneration == generation else { return false }
        pendingSessionRequestGeneration = nil
        return !isShown && !hasActiveSession
    }

    mutating func beginShow(windowVisible: Bool) -> ShowPlan {
        pendingSessionRequestGeneration = nil
        transitionGeneration &+= 1
        isShown = true
        let needsOrderIn = !windowVisible
        return ShowPlan(
            generation: transitionGeneration,
            needsOrderIn: needsOrderIn,
            appearDuration: needsOrderIn ? Self.freshOpenFadeDuration : Self.midFadeReopenDuration
        )
    }

    mutating func beginClose(animated: Bool) -> ClosePlan? {
        pendingSessionRequestGeneration = nil
        guard isShown else { return nil }
        transitionGeneration &+= 1
        isShown = false
        return ClosePlan(
            generation: transitionGeneration,
            orderOutImmediately: !animated,
            fadeDuration: animated ? Self.closeFadeDuration : 0
        )
    }

    func shouldFinalizeClose(generation: UInt64) -> Bool {
        !isShown && transitionGeneration == generation
    }

    func handleDisplayReconfiguration(windowVisible: Bool) -> EnvironmentAction {
        if isShown { return .renewOpenSurface }
        if windowVisible { return .orderOutLingeringWindow }
        return .none
    }

    func handleSleep(windowVisible: Bool) -> EnvironmentAction {
        if isShown { return .closeImmediately }
        if windowVisible { return .orderOutLingeringWindow }
        return .none
    }

    func handleWake(windowVisible: Bool) -> EnvironmentAction {
        if isShown { return .renewOpenSurface }
        if windowVisible { return .orderOutLingeringWindow }
        return .none
    }
}
