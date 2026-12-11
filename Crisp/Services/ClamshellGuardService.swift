import Foundation
import IOKit
import IOKit.pwr_mgt
import os.log

private let kPMSetClamshellSleepStateSelector: UInt32 = 12
private let kIOMessageCanSystemSleepCode: UInt32 = 0xE000_0270
private let kIOMessageSystemWillSleepCode: UInt32 = 0xE000_0280
private let kIOMessageSystemHasPoweredOnCode: UInt32 = 0xE000_0300
private let kIOMessageSystemWillPowerOnCode: UInt32 = 0xE000_0320

private func clamshellSystemPowerCallback(
    refCon: UnsafeMutableRawPointer?,
    service: io_service_t,
    messageType: UInt32,
    messageArgument: UnsafeMutableRawPointer?
) {
    _ = service
    guard let refCon else { return }
    let notifID = Int(bitPattern: messageArgument)
    let guardService = Unmanaged<ClamshellGuardService>.fromOpaque(refCon).takeUnretainedValue()
    MainActor.assumeIsolated {
        guardService.handleSystemPowerMessage(messageType, notificationID: notifID)
    }
}

/// Manages IOPMrootDomain clamshell sleep override (Selector 12), system-level Closed-Display
/// Mode (`pmset -a disablesleep 1/0`) with dual-lease arbitration (Keep Awake || Smart Dummy)
/// and Pipe-EOF crash recovery, SensorsActive powerd assertions, and the
/// IORegisterForSystemPower sleep-veto/wake client.
@MainActor
final class ClamshellGuardService: ObservableObject {
    static let shared = ClamshellGuardService()

    private static let log = Logger(subsystem: "com.crisper.app", category: "clamshell-guard")
    private static let tickleIntervalSeconds: TimeInterval = 60.0
    private static let managedSleepDisabledKey = "crisper.ManagedSleepDisabled"

    var onSystemWake: (() -> Void)?
    var onPowerWakePreSync: (() -> Void)?
    var shouldPreArmClamshellOnACWake: (() -> Bool)?
    var shouldPromoteHeadlessACWake: (() -> Bool)?

    @Published private(set) var isSystemSleepDisabled = false
    @Published private(set) var needsClosedDisplayAuthorization = false
    @Published private(set) var lastClosedDisplayError: String? = nil

    private(set) var clamshellSleepDisabled = false
    private(set) var systemSleepAssertionHeld = false
    private(set) var displaySleepAssertionHeld = false

    private var leaseArbiter = ClamshellLeaseArbiter()
    private let crashGuard = SleepDisableCrashGuard()
    private var driftMonitor: ClamshellSleepDriftMonitor?
    private var pmsetReconcileTask: Task<Void, Never>?
    private var orphanRecoveryTask: Task<Void, Never>?
    private var pendingPromptIfNeeded = false
    private var needsAnotherReconcilePass = false

    private var sysSleepAssertion: IOPMAssertionID = 0
    private var dispSleepAssertion: IOPMAssertionID = 0
    private var userActAssertion: IOPMAssertionID = 0
    private var userTickleAssertion: IOPMAssertionID = 0
    private var lastTickleTime: CFAbsoluteTime = 0
    private var tickleTimer: Timer?

    private var rootDomainConn: io_connect_t = IO_OBJECT_NULL
    private var sysPowerConn: io_connect_t = IO_OBJECT_NULL
    private var sysPowerNotifier: io_object_t = IO_OBJECT_NULL
    private var sysPowerNotifyPort: IONotificationPortRef?
    private var powerClientRegistered = false
    private var powerClientContext: UnsafeMutableRawPointer?

    private init() {
        driftMonitor = ClamshellSleepDriftMonitor(
            dependencies: .init(
                isLeaseActive: { [weak self] in
                    self?.leaseArbiter.effectiveDisableSleep ?? false
                },
                isReconcileRunning: { [weak self] in
                    self?.pmsetReconcileTask != nil
                },
                isAwaitingAuthorization: { [weak self] in
                    self?.needsClosedDisplayAuthorization ?? false
                },
                readSystemSleepDisabled: {
                    await PrivilegedHelperService.readSystemSleepDisabled()
                },
                ensureCrashGuardArmed: { [weak self] in
                    _ = self?.crashGuard.arm()
                },
                healDetectedDrift: { [weak self] in
                    guard let self else { return false }
                    return await self.handleDetectedExternalDrift()
                }
            )
        )
    }

    func start() {
        guard !powerClientRegistered else { return }
        let context = Unmanaged.passUnretained(self).toOpaque()
        var notifyPort: IONotificationPortRef?
        var notifier: io_object_t = IO_OBJECT_NULL
        let conn = IORegisterForSystemPower(
            context,
            &notifyPort,
            clamshellSystemPowerCallback,
            &notifier
        )
        guard conn != IO_OBJECT_NULL, let port = notifyPort else {
            Self.log.error("IORegisterForSystemPower failed")
            return
        }
        sysPowerConn = conn
        sysPowerNotifyPort = port
        sysPowerNotifier = notifier
        powerClientContext = context
        powerClientRegistered = true
        let source = IONotificationPortGetRunLoopSource(port).takeUnretainedValue()
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }

    func apply(decision: SmartVirtualDisplayDecision, forceTickle: Bool = false) {
        sync(
            disableClamshellSleep: decision.shouldDisableClamshellSleep,
            holdSystemSleep: decision.shouldHoldSystemSleepAssertion,
            holdDisplaySleep: decision.shouldHoldDisplaySleepAssertion,
            forceTickle: forceTickle
        )
    }

    func sync(
        disableClamshellSleep: Bool,
        holdSystemSleep: Bool,
        holdDisplaySleep: Bool,
        forceTickle: Bool = false
    ) {
        let enteredDisplayHold = holdDisplaySleep && !displaySleepAssertionHeld

        // System idle sleep assertion (SensorsActive)
        if holdSystemSleep {
            ensureAssertion(
                id: &sysSleepAssertion,
                type: kIOPMAssertionTypePreventUserIdleSystemSleep as String,
                name: "Crisper Smart Dummy Clamshell Keep-Alive"
            )
            systemSleepAssertionHeld = (sysSleepAssertion != 0)
        } else {
            releaseAssertion(&sysSleepAssertion)
            systemSleepAssertionHeld = false
        }

        // Display idle sleep + UserIsActive assertions: NEVER hold when decision says false.
        if holdDisplaySleep {
            ensureAssertion(
                id: &dispSleepAssertion,
                type: kIOPMAssertionTypePreventUserIdleDisplaySleep as String,
                name: "Crisper Smart Dummy Display Keep-Alive"
            )
            ensureAssertion(
                id: &userActAssertion,
                type: "UserIsActive",
                name: "Crisper Smart Dummy UserActive"
            )
            displaySleepAssertionHeld = (dispSleepAssertion != 0 || userActAssertion != 0)
            tickleDisplayWake(force: forceTickle || enteredDisplayHold)
            startTickleTimerIfNeeded()
        } else {
            stopTickleTimer()
            releaseAssertion(&dispSleepAssertion)
            releaseAssertion(&userActAssertion)
            releaseAssertion(&userTickleAssertion)
            lastTickleTime = 0
            displaySleepAssertionHeld = false
        }

        // Aggregate Smart Dummy clamshell lease with Keep Awake via OR arbiter so toggling
        // Smart Dummy or hot-plugging Fake HDMI never drops Keep Awake's closed-display guard.
        leaseArbiter.smartDummyClamshellLease = disableClamshellSleep
        reconcileClamshellLeases(promptIfNeeded: false)
    }

    /// Updates Keep Awake's closed-display lease (`pmset -a disablesleep 1/0` + Selector 12).
    /// Pass `promptIfNeeded: true` ONLY on explicit user activation; background/startup/power
    /// events MUST keep `promptIfNeeded: false` to avoid unexpected admin password prompts.
    func setKeepAwakeClamshellLease(_ active: Bool, promptIfNeeded: Bool = false) {
        let changed = leaseArbiter.keepAwakeClamshellLease != active
        leaseArbiter.keepAwakeClamshellLease = active
        guard changed || (active && !isSystemSleepDisabled && (promptIfNeeded || !needsClosedDisplayAuthorization)) else {
            return
        }
        reconcileClamshellLeases(promptIfNeeded: promptIfNeeded)
    }

    /// Triggers a debounced, non-reentrant check against live `pmset -g` to heal external
    /// `SleepDisabled` drift while a closed-display lease is active (never prompts for auth).
    func verifySystemSleepDisabledIfNeeded() {
        driftMonitor?.scheduleEventCheck()
    }

    /// Explicitly triggers one-time administrator authorization and activates Closed-Display Mode.
    func authorizeClosedDisplayMode() {
        guard leaseArbiter.effectiveDisableSleep else {
            _ = PrivilegedHelperService.shared.installAuthorization()
            return
        }
        reconcileClamshellLeases(promptIfNeeded: true)
    }

    /// Called by `PrivilegedHelperService` after authorization is installed/updated/removed.
    func handleAuthorizationUpdated() {
        if leaseArbiter.effectiveDisableSleep {
            reconcileClamshellLeases(promptIfNeeded: false)
        } else {
            needsClosedDisplayAuthorization = false
            lastClosedDisplayError = nil
        }
    }

    /// Restores `pmset -a disablesleep 0` before sudoers removal so uninstalling authorization
    /// never strands the Mac with sleep disabled.
    func prepareForAuthorizationRemoval() async {
        driftMonitor?.stop()
        pmsetReconcileTask?.cancel()
        pmsetReconcileTask = nil
        let wasManaged = UserDefaults.standard.bool(forKey: Self.managedSleepDisabledKey)
        guard isSystemSleepDisabled || wasManaged else {
            crashGuard.disarm()
            return
        }
        let result = await PrivilegedHelperService.shared.execute(
            .setSleepDisabled(false),
            promptIfNeeded: false,
            recordError: false
        )
        if case .success = result {
            isSystemSleepDisabled = false
            UserDefaults.standard.set(false, forKey: Self.managedSleepDisabledKey)
        }
        crashGuard.disarm()
    }

    /// Clears Keep Awake's lease immediately during app shutdown prior to synchronous teardown.
    func clearKeepAwakeLeaseForShutdown() {
        leaseArbiter.keepAwakeClamshellLease = false
    }

    /// Re-asserts Selector 12 synchronously on hotplug/clamshell callbacks while armed.
    func reinforceIfArmed() {
        guard clamshellSleepDisabled || leaseArbiter.effectiveDisableSleep else { return }
        setRootDomainClamshellSleepDisabled(true)
        clamshellSleepDisabled = true
    }

    func tickleDisplayWake(force: Bool = false) {
        guard displaySleepAssertionHeld else { return }
        let now = CFAbsoluteTimeGetCurrent()
        guard force || userTickleAssertion == 0 || (now - lastTickleTime) >= Self.tickleIntervalSeconds else {
            return
        }
        var rc = IOPMAssertionDeclareUserActivity(
            "Crisper Smart Dummy Display Wake" as CFString,
            kIOPMUserActiveLocal,
            &userTickleAssertion
        )
        if rc != kIOReturnSuccess && userTickleAssertion != 0 {
            IOPMAssertionRelease(userTickleAssertion)
            userTickleAssertion = 0
            rc = IOPMAssertionDeclareUserActivity(
                "Crisper Smart Dummy Display Wake" as CFString,
                kIOPMUserActiveLocal,
                &userTickleAssertion
            )
        }
        if rc == kIOReturnSuccess {
            lastTickleTime = now
        }
    }

    /// Resets kernel global IOPMrootDomain Selector 12 (`setDisableClamShellSleep(false)`) at
    /// startup when the guard is not actively needed, recovering cleanly from a prior crash/SIGKILL.
    func resetStaleDisableIfNeeded() {
        guard !clamshellSleepDisabled && !leaseArbiter.effectiveDisableSleep else { return }
        setRootDomainClamshellSleepDisabled(false)
        if rootDomainConn != IO_OBJECT_NULL {
            IOServiceClose(rootDomainConn)
            rootDomainConn = IO_OBJECT_NULL
        }
        Self.log.notice("Reset stale IOPMrootDomain clamshell-sleep disable state at startup")
    }

    /// Checks at startup whether a previous crash/SIGKILL left `pmset SleepDisabled == 1` while
    /// no active lease requires it, and restores `pmset -a disablesleep 0` without prompting.
    func recoverOrphanedSleepDisabledIfNeeded() {
        let managed = UserDefaults.standard.bool(forKey: Self.managedSleepDisabledKey)
        guard managed, !leaseArbiter.effectiveDisableSleep else { return }
        orphanRecoveryTask?.cancel()
        orphanRecoveryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let liveDisabled = await PrivilegedHelperService.readSystemSleepDisabled()
            guard !Task.isCancelled else { return }
            let stillManaged = UserDefaults.standard.bool(forKey: Self.managedSleepDisabledKey)
            if self.leaseArbiter.shouldRunStartupOrphanCleanup(
                managedSleepDisabledFlag: stillManaged,
                systemSleepDisabled: liveDisabled
            ) {
                let res = await PrivilegedHelperService.shared.execute(
                    .setSleepDisabled(false),
                    promptIfNeeded: false,
                    recordError: false
                )
                if case .success = res {
                    self.isSystemSleepDisabled = false
                    UserDefaults.standard.set(false, forKey: Self.managedSleepDisabledKey)
                    Self.log.notice("Recovered orphaned pmset disablesleep 1 at startup")
                }
            } else if liveDisabled == false && !self.leaseArbiter.effectiveDisableSleep {
                self.isSystemSleepDisabled = false
                UserDefaults.standard.set(false, forKey: Self.managedSleepDisabledKey)
            }
            self.orphanRecoveryTask = nil
        }
    }

    /// Releases ONLY Smart Dummy's power assertions and Smart Dummy's clamshell lease without
    /// disturbing Keep Awake's active closed-display lease.
    func releaseSmartDummy() {
        releaseSmartDummyAssertions()
        leaseArbiter.smartDummyClamshellLease = false
        reconcileClamshellLeases(promptIfNeeded: false)
    }

    /// Releases all power assertions and restores normal clamshell sleep synchronously.
    func releaseAll() {
        driftMonitor?.stop()
        releaseSmartDummyAssertions()
        leaseArbiter.keepAwakeClamshellLease = false
        leaseArbiter.smartDummyClamshellLease = false

        if clamshellSleepDisabled || rootDomainConn != IO_OBJECT_NULL {
            setRootDomainClamshellSleepDisabled(false)
        }
        clamshellSleepDisabled = false
        needsClosedDisplayAuthorization = false
        lastClosedDisplayError = nil
    }

    /// Synchronous teardown called on app termination. Idempotent and bounded to <= 1.5s.
    func shutdown() {
        driftMonitor?.stop()
        pmsetReconcileTask?.cancel()
        pmsetReconcileTask = nil
        orphanRecoveryTask?.cancel()
        orphanRecoveryTask = nil
        pendingPromptIfNeeded = false
        needsAnotherReconcilePass = false

        let needsPmsetReset = isSystemSleepDisabled
            || UserDefaults.standard.bool(forKey: Self.managedSleepDisabledKey)

        releaseAll()

        if needsPmsetReset {
            let restored = PrivilegedHelperService.executeSyncWithTimeout(
                .setSleepDisabled(false),
                timeout: 1.5
            )
            if restored {
                isSystemSleepDisabled = false
                UserDefaults.standard.set(false, forKey: Self.managedSleepDisabledKey)
                crashGuard.disarm()
                Self.log.notice("Restored pmset disablesleep 0 synchronously during shutdown")
            } else {
                // If bounded sync restore failed/timed out, leave crashGuard armed only if it
                // can still run on pipe EOF? Better: disarm cleanly if not running or keep
                // shutdown deterministic; check live state and log.
                Self.log.error("Synchronous pmset disablesleep 0 restore did not complete during shutdown")
                crashGuard.disarm()
            }
        } else {
            crashGuard.disarm()
        }

        if rootDomainConn != IO_OBJECT_NULL {
            IOServiceClose(rootDomainConn)
            rootDomainConn = IO_OBJECT_NULL
        }

        if powerClientRegistered {
            if let port = sysPowerNotifyPort {
                let source = IONotificationPortGetRunLoopSource(port).takeUnretainedValue()
                CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            }
            if sysPowerNotifier != IO_OBJECT_NULL {
                IODeregisterForSystemPower(&sysPowerNotifier)
                sysPowerNotifier = IO_OBJECT_NULL
            }
            if let port = sysPowerNotifyPort {
                IONotificationPortDestroy(port)
                sysPowerNotifyPort = nil
            }
            if sysPowerConn != IO_OBJECT_NULL {
                IOServiceClose(sysPowerConn)
                sysPowerConn = IO_OBJECT_NULL
            }
            powerClientContext = nil
            powerClientRegistered = false
        }
    }

    // MARK: - Dual-Lease Reconciliation

    private func reconcileClamshellLeases(promptIfNeeded: Bool) {
        let target = leaseArbiter.effectiveDisableSleep

        // 1. Synchronous kernel Selector 12 update (zero latency ahead of lid-close).
        if target {
            setRootDomainClamshellSleepDisabled(true)
            clamshellSleepDisabled = true
        } else if clamshellSleepDisabled {
            setRootDomainClamshellSleepDisabled(false)
            clamshellSleepDisabled = false
        }

        if !target {
            needsClosedDisplayAuthorization = false
            lastClosedDisplayError = nil
        }

        // Keep periodic external-drift verification active strictly while a lease is held.
        driftMonitor?.syncTimer(leaseActive: target)

        // 2. Serialized async pmset + Pipe-EOF crash guard reconciliation.
        if promptIfNeeded {
            pendingPromptIfNeeded = true
        }
        if pmsetReconcileTask != nil {
            needsAnotherReconcilePass = true
            return
        }
        pmsetReconcileTask = Task { @MainActor [weak self] in
            await self?.runPmsetReconcileLoop()
        }
    }

    private func handleDetectedExternalDrift() async -> Bool {
        guard leaseArbiter.effectiveDisableSleep, pmsetReconcileTask == nil else {
            return false
        }
        Self.log.notice(
            "Detected external drift (SleepDisabled=0 while lease active); re-applying pmset disablesleep 1"
        )
        isSystemSleepDisabled = false
        setRootDomainClamshellSleepDisabled(true)
        clamshellSleepDisabled = true
        reconcileClamshellLeases(promptIfNeeded: false)
        if let task = pmsetReconcileTask {
            await task.value
        }
        return isSystemSleepDisabled
    }

    private func runPmsetReconcileLoop() async {
        defer { pmsetReconcileTask = nil }
        while !Task.isCancelled {
            needsAnotherReconcilePass = false
            let shouldPrompt = pendingPromptIfNeeded
            pendingPromptIfNeeded = false
            let desired = leaseArbiter.effectiveDisableSleep

            if desired {
                await reconcileDisableSleepOn(shouldPrompt: shouldPrompt)
            } else {
                await reconcileDisableSleepOff()
            }

            if !needsAnotherReconcilePass
                && !pendingPromptIfNeeded
                && leaseArbiter.effectiveDisableSleep == desired {
                break
            }
        }
    }

    private func reconcileDisableSleepOn(shouldPrompt: Bool) async {
        if isSystemSleepDisabled {
            _ = crashGuard.arm()
            needsClosedDisplayAuthorization = false
            lastClosedDisplayError = nil
            return
        }

        _ = crashGuard.arm()
        let result = await PrivilegedHelperService.shared.execute(
            .setSleepDisabled(true),
            promptIfNeeded: shouldPrompt,
            recordError: shouldPrompt
        )

        // If the lease was released while sudo/osascript ran, mark the state accurately and loop.
        guard leaseArbiter.effectiveDisableSleep else {
            if case .success = result {
                UserDefaults.standard.set(true, forKey: Self.managedSleepDisabledKey)
                isSystemSleepDisabled = true
            } else {
                crashGuard.disarm()
            }
            needsAnotherReconcilePass = true
            return
        }

        switch result {
        case .success:
            UserDefaults.standard.set(true, forKey: Self.managedSleepDisabledKey)
            isSystemSleepDisabled = true
            needsClosedDisplayAuthorization = false
            lastClosedDisplayError = nil
            Self.log.notice("Closed-display mode enabled (pmset -a disablesleep 1)")
        case let .failure(error):
            crashGuard.disarm()
            isSystemSleepDisabled = false
            if error == .authorizationCancelled || PrivilegedHelperService.isMissingAuthorizationError(error) {
                needsClosedDisplayAuthorization = true
                lastClosedDisplayError = nil
                Self.log.notice("Closed-display mode requires administrator authorization; using IOKit fallback")
            } else {
                needsClosedDisplayAuthorization = false
                lastClosedDisplayError = error.localizedDescription
                Self.log.error("Failed to enable closed-display mode: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func reconcileDisableSleepOff() async {
        needsClosedDisplayAuthorization = false
        lastClosedDisplayError = nil
        let wasManaged = UserDefaults.standard.bool(forKey: Self.managedSleepDisabledKey)
        guard isSystemSleepDisabled || wasManaged else {
            crashGuard.disarm()
            return
        }

        let result = await PrivilegedHelperService.shared.execute(
            .setSleepDisabled(false),
            promptIfNeeded: false,
            recordError: false
        )
        switch result {
        case .success:
            isSystemSleepDisabled = false
            UserDefaults.standard.set(false, forKey: Self.managedSleepDisabledKey)
            crashGuard.disarm()
            Self.log.notice("Closed-display mode restored (pmset -a disablesleep 0)")
        case let .failure(error):
            let liveDisabled = await PrivilegedHelperService.readSystemSleepDisabled()
            if liveDisabled == false {
                isSystemSleepDisabled = false
                UserDefaults.standard.set(false, forKey: Self.managedSleepDisabledKey)
            } else {
                isSystemSleepDisabled = (liveDisabled == true)
                Self.log.error("Failed to restore pmset disablesleep 0: \(error.localizedDescription, privacy: .public)")
            }
            crashGuard.disarm()
        }
    }

    private func releaseSmartDummyAssertions() {
        stopTickleTimer()
        releaseAssertion(&sysSleepAssertion)
        releaseAssertion(&dispSleepAssertion)
        releaseAssertion(&userActAssertion)
        releaseAssertion(&userTickleAssertion)
        lastTickleTime = 0
        systemSleepAssertionHeld = false
        displaySleepAssertionHeld = false
    }

    // MARK: - System Power Callback

    fileprivate func handleSystemPowerMessage(_ messageType: UInt32, notificationID notifID: Int) {
        switch messageType {
        case kIOMessageCanSystemSleepCode:
            let shouldVeto = leaseArbiter.effectiveDisableSleep
                || clamshellSleepDisabled
                || (shouldPreArmClamshellOnACWake?() == true)
            if shouldVeto {
                setRootDomainClamshellSleepDisabled(true)
                clamshellSleepDisabled = true
                if displaySleepAssertionHeld {
                    tickleDisplayWake(force: true)
                }
                IOCancelPowerChange(sysPowerConn, notifID)
            } else {
                IOAllowPowerChange(sysPowerConn, notifID)
            }
        case kIOMessageSystemWillSleepCode:
            IOAllowPowerChange(sysPowerConn, notifID)
        case kIOMessageSystemWillPowerOnCode:
            preArmForWakeIfNeeded()
        case kIOMessageSystemHasPoweredOnCode:
            preArmForWakeIfNeeded()
            onSystemWake?()
            verifySystemSleepDisabledIfNeeded()
        default:
            break
        }
    }

    private func preArmForWakeIfNeeded() {
        onPowerWakePreSync?()
        let smartDummyPreArm = shouldPreArmClamshellOnACWake?() == true
        guard leaseArbiter.effectiveDisableSleep || clamshellSleepDisabled || smartDummyPreArm else { return }
        setRootDomainClamshellSleepDisabled(true)
        clamshellSleepDisabled = true
        guard smartDummyPreArm else { return }
        ensureAssertion(
            id: &sysSleepAssertion,
            type: kIOPMAssertionTypePreventUserIdleSystemSleep as String,
            name: "Crisper Smart Dummy Clamshell Keep-Alive"
        )
        systemSleepAssertionHeld = (sysSleepAssertion != 0)
        if displaySleepAssertionHeld {
            tickleDisplayWake(force: true)
        } else if shouldPromoteHeadlessACWake?() == true {
            declareWakePromotionUserActivity()
        }
    }

    private func declareWakePromotionUserActivity() {
        releaseAssertion(&userTickleAssertion)
        let rc = IOPMAssertionDeclareUserActivity(
            "Crisper Smart Dummy Display Wake" as CFString,
            kIOPMUserActiveLocal,
            &userTickleAssertion
        )
        if rc == kIOReturnSuccess {
            lastTickleTime = CFAbsoluteTimeGetCurrent()
        }
    }

    // MARK: - Private Helpers

    private func startTickleTimerIfNeeded() {
        guard tickleTimer == nil else { return }
        let timer = Timer(timeInterval: Self.tickleIntervalSeconds, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tickleDisplayWake(force: false)
            }
        }
        timer.tolerance = 5.0
        RunLoop.main.add(timer, forMode: .common)
        tickleTimer = timer
    }

    private func stopTickleTimer() {
        tickleTimer?.invalidate()
        tickleTimer = nil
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

    private func releaseAssertion(_ id: inout IOPMAssertionID) {
        guard id != 0 else { return }
        IOPMAssertionRelease(id)
        id = 0
    }

    private func setRootDomainClamshellSleepDisabled(_ disableSleep: Bool) {
        for _ in 0..<2 {
            if rootDomainConn == IO_OBJECT_NULL {
                let rootDomain = IOServiceGetMatchingService(
                    kIOMainPortDefault,
                    IOServiceMatching("IOPMrootDomain")
                )
                if rootDomain != IO_OBJECT_NULL {
                    IOServiceOpen(rootDomain, mach_task_self_, 0, &rootDomainConn)
                    IOObjectRelease(rootDomain)
                }
            }
            guard rootDomainConn != IO_OBJECT_NULL else { break }
            var inScalar: UInt64 = disableSleep ? 1 : 0
            var outCount: UInt32 = 0
            let kr = IOConnectCallScalarMethod(
                rootDomainConn,
                kPMSetClamshellSleepStateSelector,
                &inScalar,
                1,
                nil,
                &outCount
            )
            if kr == KERN_SUCCESS {
                break
            }
            IOServiceClose(rootDomainConn)
            rootDomainConn = IO_OBJECT_NULL
        }
    }
}
