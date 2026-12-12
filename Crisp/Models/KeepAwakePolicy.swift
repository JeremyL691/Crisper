import Foundation

/// Conservative power-source reading distinguishing confirmed AC, confirmed battery/UPS,
/// and transient/unreadable IOKit states on battery-equipped laptops.
enum PowerSourceState: String, Codable, Equatable, Sendable {
    case ac
    case battery
    case unknown
}

enum KeepAwakeMode: String, Codable, CaseIterable, Identifiable, Equatable, Sendable {
    case alwaysAwake
    case onACPower

    var id: String { rawValue }
}

struct KeepAwakeConfig: Codable, Equatable, Sendable {
    var isEnabled: Bool = false
    var mode: KeepAwakeMode = .onACPower
}

enum KeepAwakePhase: String, Codable, Equatable, Sendable {
    case disabled
    case suspendedOnBattery
    case active
}

struct KeepAwakeDecision: Equatable, Sendable {
    let phase: KeepAwakePhase
    let shouldHoldAssertion: Bool
    let shouldDisableSystemSleep: Bool
    let isClosedDisplayBatteryCutoffActive: Bool

    init(
        phase: KeepAwakePhase,
        shouldHoldAssertion: Bool,
        shouldDisableSystemSleep: Bool = false,
        isClosedDisplayBatteryCutoffActive: Bool = false
    ) {
        self.phase = phase
        self.shouldHoldAssertion = shouldHoldAssertion
        self.shouldDisableSystemSleep = shouldDisableSystemSleep
        self.isClosedDisplayBatteryCutoffActive = isClosedDisplayBatteryCutoffActive
    }
}

/// What made Keep Awake re-evaluate. Power-source notifications also fire for every
/// battery percentage or time-remaining change, so they are not a reason to light the display.
enum KeepAwakeEvaluationTrigger: Equatable, Sendable {
    case control
    case powerSourceChange
    case systemWake
}

enum KeepAwakePolicy {
    /// Hard battery floor for closed-display system sleep disable (`pmset disablesleep 1`)
    /// in Always Awake mode while unplugged, preventing deep discharge or bag overheating.
    static let batteryClosedDisplayCutoffPercent = 20

    static func evaluate(
        config: KeepAwakeConfig,
        isOnACPower: Bool,
        batteryPercent: Int? = nil,
        isDisabledByPolicy: Bool = false
    ) -> KeepAwakeDecision {
        evaluate(
            config: config,
            powerSource: isOnACPower ? .ac : .battery,
            batteryPercent: batteryPercent,
            hasInternalBattery: batteryPercent != nil,
            isDisabledByPolicy: isDisabledByPolicy
        )
    }

    static func evaluate(
        config: KeepAwakeConfig,
        powerSource: PowerSourceState,
        batteryPercent: Int? = nil,
        hasInternalBattery: Bool = false,
        isDisabledByPolicy: Bool = false
    ) -> KeepAwakeDecision {
        guard !isDisabledByPolicy, config.isEnabled else {
            return KeepAwakeDecision(
                phase: .disabled,
                shouldHoldAssertion: false,
                shouldDisableSystemSleep: false,
                isClosedDisplayBatteryCutoffActive: false
            )
        }

        switch config.mode {
        case .alwaysAwake:
            switch powerSource {
            case .ac:
                return KeepAwakeDecision(
                    phase: .active,
                    shouldHoldAssertion: true,
                    shouldDisableSystemSleep: true,
                    isClosedDisplayBatteryCutoffActive: false
                )
            case .unknown:
                // Conservative: never assume AC or sufficient charge when power source is unreadable.
                return KeepAwakeDecision(
                    phase: .active,
                    shouldHoldAssertion: true,
                    shouldDisableSystemSleep: false,
                    isClosedDisplayBatteryCutoffActive: hasInternalBattery
                )
            case .battery:
                let lowBatteryCutoff: Bool
                if let pct = batteryPercent {
                    lowBatteryCutoff = pct <= batteryClosedDisplayCutoffPercent
                } else {
                    // On battery-equipped laptops, unreadable battery % conservatively blocks global sleep disable.
                    lowBatteryCutoff = hasInternalBattery
                }
                return KeepAwakeDecision(
                    phase: .active,
                    shouldHoldAssertion: true,
                    shouldDisableSystemSleep: !lowBatteryCutoff,
                    isClosedDisplayBatteryCutoffActive: lowBatteryCutoff
                )
            }
        case .onACPower:
            if powerSource == .ac {
                return KeepAwakeDecision(
                    phase: .active,
                    shouldHoldAssertion: true,
                    shouldDisableSystemSleep: true,
                    isClosedDisplayBatteryCutoffActive: false
                )
            }
            return KeepAwakeDecision(
                phase: .suspendedOnBattery,
                shouldHoldAssertion: false,
                shouldDisableSystemSleep: false,
                isClosedDisplayBatteryCutoffActive: false
            )
        }
    }

    /// Declares user activity (which powers the display on) only when assertions come back
    /// after a battery suspension, or on a system wake while on AC.
    static func shouldDeclareUserActivity(
        previousPhase: KeepAwakePhase,
        decision: KeepAwakeDecision,
        isOnACPower: Bool,
        trigger: KeepAwakeEvaluationTrigger
    ) -> Bool {
        guard decision.shouldHoldAssertion, decision.phase == .active else { return false }
        if previousPhase == .suspendedOnBattery { return true }
        return trigger == .systemWake && isOnACPower
    }
}
