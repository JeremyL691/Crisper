import AppKit
import Combine
import Foundation
import IOKit.ps
import IOKit.pwr_mgt
import os.log

private func keepAwakePowerSourceCallback(_ context: UnsafeMutableRawPointer?) {
    guard let context else { return }
    let service = Unmanaged<KeepAwakeService>.fromOpaque(context).takeUnretainedValue()
    MainActor.assumeIsolated {
        service.syncForPowerSourceChange()
    }
}

/// Manages dual-mode IOKit power assertions (`Always Awake` and `On AC Power`) fused with
/// Closed-Display Mode (`pmset -a disablesleep 1/0` via `ClamshellGuardService`) so closing the
/// lid keeps the Mac awake on AC (and above 20% battery in Always Awake) and restores normal
/// sleep immediately on unplug, low battery, toggle off, or exit.
@MainActor
final class KeepAwakeService: ObservableObject {
    static let shared = KeepAwakeService()

    private static let log = Logger(subsystem: "com.crisper.app", category: "keep-awake")
    private static let configKey = "crisper.KeepAwakeConfig"

    @Published private(set) var config: KeepAwakeConfig
    @Published private(set) var phase: KeepAwakePhase = .disabled
    @Published private(set) var isOnACPower: Bool
    @Published private(set) var batteryPercent: Int?
    @Published private(set) var isActive: Bool = false
    @Published private(set) var isClosedDisplayActive: Bool = false
    @Published private(set) var isClosedDisplayBatteryCutoffActive: Bool = false
    @Published private(set) var needsClosedDisplayAuthorization: Bool = false

    var isEnabled: Bool { config.isEnabled }
    var mode: KeepAwakeMode { config.mode }

    private var displayAssertion: IOPMAssertionID = 0
    private var systemAssertion: IOPMAssertionID = 0
    private var wakeTickleAssertion: IOPMAssertionID = 0
    private var monitoringStarted = false
    private var powerSourceRunLoopSource: CFRunLoopSource?
    private var wakeObserver: NSObjectProtocol?
    private var powerResampleTask: Task<Void, Never>?
    private var powerResampleAttempts = 0
    private var clamshellCancellables = Set<AnyCancellable>()

    private init() {
        let initialConfig = Self.loadConfig()
        let powerSource = PowerAndTopologyMonitor.readPowerSourceState()
        let battery = PowerAndTopologyMonitor.readBatteryPercentage()
        let hasBattery = PowerAndTopologyMonitor.hasInternalBattery
        let decision = KeepAwakePolicy.evaluate(
            config: initialConfig,
            powerSource: powerSource,
            batteryPercent: battery,
            hasInternalBattery: hasBattery,
            isDisabledByPolicy: Self.isDisabledByPolicy
        )
        config = initialConfig
        isOnACPower = (powerSource == .ac)
        batteryPercent = battery
        phase = decision.phase
        isClosedDisplayBatteryCutoffActive = decision.isClosedDisplayBatteryCutoffActive

        let clamshell = ClamshellGuardService.shared
        isClosedDisplayActive = clamshell.isSystemSleepDisabled
        needsClosedDisplayAuthorization = clamshell.needsClosedDisplayAuthorization

        clamshell.$isSystemSleepDisabled
            .removeDuplicates()
            .sink { [weak self] active in
                self?.isClosedDisplayActive = active
            }
            .store(in: &clamshellCancellables)
        clamshell.$needsClosedDisplayAuthorization
            .removeDuplicates()
            .sink { [weak self] needed in
                self?.needsClosedDisplayAuthorization = needed
            }
            .store(in: &clamshellCancellables)
    }

    /// True when a configuration profile sets `crisp.disableKeepAwake` = true; managed
    /// values outrank the user's own, so a `defaults write` cannot switch it back on.
    static var isDisabledByPolicy: Bool {
        UserDefaults.standard.bool(forKey: "crisp.disableKeepAwake")
    }

    // MARK: - Lifecycle

    func startMonitoring() {
        guard !monitoringStarted else { return }
        monitoringStarted = true

        let ctx = Unmanaged.passUnretained(self).toOpaque()
        if let source = IOPSNotificationCreateRunLoopSource(keepAwakePowerSourceCallback, ctx)?.takeRetainedValue() {
            powerSourceRunLoopSource = source
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        }

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.syncForSystemWake(reason: "WorkspaceDidWake")
            }
        }

        evaluate(reason: "Startup")
    }

    /// R4-6: Reversible pre-termination pause for `applicationShouldTerminate`: releases active
    /// power assertions immediately WITHOUT unregistering power-source / wake observers so a
    /// cancelled quit can restore Keep Awake cleanly via `resumeAfterCancelledTermination()`.
    func prepareForTermination() {
        powerResampleTask?.cancel()
        powerResampleTask = nil
        powerResampleAttempts = 0
        releaseAllAssertions()
        isActive = false
        isClosedDisplayBatteryCutoffActive = false
        phase = .disabled
    }

    /// R4-6: Re-evaluates Keep Awake assertions and closed-display lease after quit is cancelled.
    func resumeAfterCancelledTermination() {
        evaluate(reason: "TerminationCancelled", promptAuthorizationIfNeeded: false)
    }

    /// Releases all active assertions and unregisters power/wake monitors without
    /// altering persisted `config`.
    func shutdown() {
        powerResampleTask?.cancel()
        powerResampleTask = nil
        powerResampleAttempts = 0
        if let obs = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            wakeObserver = nil
        }
        if let source = powerSourceRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            powerSourceRunLoopSource = nil
        }
        monitoringStarted = false
        releaseAllAssertions()
        ClamshellGuardService.shared.clearKeepAwakeLeaseForShutdown()
        isActive = false
        isClosedDisplayBatteryCutoffActive = false
        phase = .disabled
    }

    // MARK: - Controls

    func setEnabled(_ enabled: Bool) {
        if enabled && Self.isDisabledByPolicy {
            evaluate(reason: "DisabledByPolicy")
            return
        }
        guard config.isEnabled != enabled else {
            evaluate(reason: "SetEnabledSync")
            return
        }
        config.isEnabled = enabled
        persistConfig()
        evaluate(
            reason: enabled ? "UserEnabled" : "UserDisabled",
            promptAuthorizationIfNeeded: enabled
        )
    }

    func setActive(_ on: Bool) {
        setEnabled(on)
    }

    func setMode(_ mode: KeepAwakeMode) {
        guard config.mode != mode else { return }
        config.mode = mode
        persistConfig()
        evaluate(reason: "ModeChanged", promptAuthorizationIfNeeded: config.isEnabled)
    }

    func selectMode(_ mode: KeepAwakeMode) {
        if Self.isDisabledByPolicy {
            evaluate(reason: "DisabledByPolicy")
            return
        }
        config.mode = mode
        config.isEnabled = true
        persistConfig()
        evaluate(reason: "ModeSelected", promptAuthorizationIfNeeded: true)
    }

    /// Explicitly prompts for one-time administrator authorization to enable Closed-Display Mode.
    func authorizeClosedDisplayMode() {
        ClamshellGuardService.shared.authorizeClosedDisplayMode()
    }

    func syncForPowerSourceChange() {
        evaluate(reason: "PowerSourceChange", trigger: .powerSourceChange)
    }

    /// Re-evaluates assertions on kernel power-wake notifications (which include DarkWakes)
    /// without declaring user activity, so overnight maintenance wakes do not light the screen.
    func syncForPowerWake(reason: String) {
        evaluate(reason: reason, trigger: .powerSourceChange)
        ClamshellGuardService.shared.verifySystemSleepDisabledIfNeeded()
    }

    func syncForSystemWake(reason: String) {
        evaluate(reason: reason, trigger: .systemWake)
        ClamshellGuardService.shared.verifySystemSleepDisabledIfNeeded()
    }

    // MARK: - Evaluation & Assertions

    private func evaluate(
        reason: String,
        trigger: KeepAwakeEvaluationTrigger = .control,
        promptAuthorizationIfNeeded: Bool = false
    ) {
        let powerSource = PowerAndTopologyMonitor.readPowerSourceState()
        let onAC = (powerSource == .ac)
        let battery = PowerAndTopologyMonitor.readBatteryPercentage()
        let hasBattery = PowerAndTopologyMonitor.hasInternalBattery
        isOnACPower = onAC
        batteryPercent = battery

        let previousPhase = phase
        let previousCutoff = isClosedDisplayBatteryCutoffActive
        let decision = KeepAwakePolicy.evaluate(
            config: config,
            powerSource: powerSource,
            batteryPercent: battery,
            hasInternalBattery: hasBattery,
            isDisabledByPolicy: Self.isDisabledByPolicy
        )
        phase = decision.phase
        isClosedDisplayBatteryCutoffActive = decision.isClosedDisplayBatteryCutoffActive

        if previousPhase != decision.phase || previousCutoff != decision.isClosedDisplayBatteryCutoffActive {
            let batDesc = battery.map { "\($0)%" } ?? "none"
            Self.log.notice(
                "[\(reason, privacy: .public)] keep-awake \(previousPhase.rawValue, privacy: .public) -> \(decision.phase.rawValue, privacy: .public) (mode=\(self.config.mode.rawValue, privacy: .public), power=\(powerSource.rawValue, privacy: .public), bat=\(batDesc, privacy: .public), disableSleep=\(decision.shouldDisableSystemSleep, privacy: .public))"
            )
        }

        let needsResample = config.isEnabled && !Self.isDisabledByPolicy && (
            powerSource == .unknown || (hasBattery && powerSource == .battery && battery == nil)
        )
        if needsResample {
            schedulePowerResampleIfNeeded()
        } else {
            powerResampleTask?.cancel()
            powerResampleTask = nil
            powerResampleAttempts = 0
        }

        if decision.shouldHoldAssertion {
            ensureAssertion(
                id: &displayAssertion,
                type: kIOPMAssertionTypePreventUserIdleDisplaySleep as String,
                name: "Crisper Keep Awake Display"
            )
            ensureAssertion(
                id: &systemAssertion,
                type: kIOPMAssertionTypePreventUserIdleSystemSleep as String,
                name: "Crisper Keep Awake System"
            )
            isActive = (displayAssertion != 0 || systemAssertion != 0)

            if isActive,
               KeepAwakePolicy.shouldDeclareUserActivity(
                previousPhase: previousPhase,
                decision: decision,
                isOnACPower: onAC,
                trigger: trigger
            ) {
                declareWakeUserActivity()
            }
        } else {
            releaseAllAssertions()
            isActive = false
        }

        // Fuse Closed-Display Mode directly into Keep Awake via ClamshellGuardService's
        // dual-lease arbiter; never prompt silently on startup/power/wake events.
        ClamshellGuardService.shared.setKeepAwakeClamshellLease(
            decision.shouldDisableSystemSleep,
            promptIfNeeded: promptAuthorizationIfNeeded
        )
    }

    private func schedulePowerResampleIfNeeded() {
        guard monitoringStarted, powerResampleTask == nil, powerResampleAttempts < 3 else { return }
        powerResampleAttempts += 1
        powerResampleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard let self, !Task.isCancelled else { return }
            self.powerResampleTask = nil
            self.evaluate(reason: "PowerSourceResample", trigger: .powerSourceChange)
        }
    }

    private func ensureAssertion(id: inout IOPMAssertionID, type: String, name: String) {
        guard id == 0 else { return }
        let properties: [String: Any] = [
            kIOPMAssertionTypeKey as String: type,
            kIOPMAssertionNameKey as String: name,
            kIOPMAssertionLevelKey as String: kIOPMAssertionLevelOn,
            "SensorsActive": true
        ]
        var createdID: IOPMAssertionID = 0
        let rc = IOPMAssertionCreateWithProperties(properties as CFDictionary, &createdID)
        if rc == kIOReturnSuccess {
            id = createdID
        } else {
            Self.log.error("IOPMAssertionCreateWithProperties(\(type, privacy: .public)) failed: \(rc, privacy: .public)")
        }
    }

    private func declareWakeUserActivity() {
        guard isActive else { return }
        releaseAssertion(&wakeTickleAssertion)
        _ = IOPMAssertionDeclareUserActivity(
            "Crisper Keep Awake AC Resume" as CFString,
            kIOPMUserActiveLocal,
            &wakeTickleAssertion
        )
    }

    private func releaseAllAssertions() {
        releaseAssertion(&displayAssertion)
        releaseAssertion(&systemAssertion)
        releaseAssertion(&wakeTickleAssertion)
    }

    private func releaseAssertion(_ id: inout IOPMAssertionID) {
        guard id != 0 else { return }
        IOPMAssertionRelease(id)
        id = 0
    }

    // MARK: - Persistence

    private static func loadConfig() -> KeepAwakeConfig {
        guard let data = UserDefaults.standard.data(forKey: configKey),
              let decoded = try? JSONDecoder().decode(KeepAwakeConfig.self, from: data) else {
            return KeepAwakeConfig()
        }
        return decoded
    }

    private func persistConfig() {
        guard let data = try? JSONEncoder().encode(config) else { return }
        UserDefaults.standard.set(data, forKey: Self.configKey)
    }
}
