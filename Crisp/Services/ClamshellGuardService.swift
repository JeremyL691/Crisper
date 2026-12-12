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

    private let markerStore = SleepDisableMarkerStore.default
    private let crashGuard = SleepDisableCrashGuard.makeBundled(
        lockPath: SleepDisableMarkerStore.default.lockURL.path
    )
    private var sleepController: ClamshellSleepController!
    private var driftMonitor: ClamshellSleepDriftMonitor?
    private var orphanRecoveryTask: Task<Void, Never>?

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
        let store = markerStore
        sleepController = ClamshellSleepController(
            dependencies: .init(
                readManagedFlag: {
                    UserDefaults.standard.bool(forKey: Self.managedSleepDisabledKey)
                        || store.markerExists()
                },
                writeManagedFlag: { managed in
                    if managed {
                        guard store.markEnabled() else {
                            Self.log.error("Failed to durably persist sleep-disabled.flag; aborting pmset ON")
                            return false
                        }
                        UserDefaults.standard.set(true, forKey: Self.managedSleepDisabledKey)
                        return true
                    } else {
                        store.removeMarkerSync()
                        UserDefaults.standard.set(false, forKey: Self.managedSleepDisabledKey)
                        return true
                    }
                },
                setSelector12: { [weak self] disableSleep in
                    guard let self else { return false }
                    return self.setRootDomainClamshellSleepDisabled(disableSleep)
                },
                armCrashGuard: { [weak self] scope in
                    self?.crashGuard.arm(scope: scope) ?? false
                },
                disarmCrashGuard: { [weak self] in
                    self?.crashGuard.disarm()
                },
                preserveCrashGuardForExit: { [weak self] in
                    self?.crashGuard.preserveArmedForProcessExit()
                },
                isCrashGuardArmed: { [weak self] in
                    self?.crashGuard.isArmed ?? false
                },
                canCrashGuardResetSelector12: { [weak self] in
                    self?.crashGuard.canResetSelector12 ?? false
                },
                executePmset: { [weak self] disableSleep, promptIfNeeded, recordError in
                    guard let self else { return .failure(.executionFailed("ClamshellGuardService deallocated")) }
                    return await self.executePmsetFromController(
                        disableSleep: disableSleep,
                        promptIfNeeded: promptIfNeeded,
                        recordError: recordError
                    )
                },
                executePmsetSync: { disableSleep, timeout in
                    PrivilegedHelperService.executeSyncWithTimeout(
                        .setSleepDisabled(disableSleep),
                        timeout: timeout
                    )
                },
                readSystemSleepDisabled: { timeout in
                    await PrivilegedHelperService.readSystemSleepDisabled(timeout: timeout)
                },
                readSystemSleepDisabledSync: { timeout in
                    PrivilegedHelperService.readSystemSleepDisabledSync(timeout: timeout)
                },
                drainInFlightPmsetSync: { timeout in
                    _ = PrivilegedHelperService.drainOrAbortInFlightPmsetSync(timeout: timeout)
                },
                drainPendingOnWithoutSealingSync: { timeout in
                    PrivilegedHelperService.drainPendingOnWithoutSealingSync(timeout: timeout)
                },
                drainAndCheckAllFinishedSync: { timeout in
                    PrivilegedHelperService.drainOrAbortInFlightPmsetSync(timeout: timeout)
                },
                isAuthorized: {
                    PrivilegedHelperService.shared.refreshStatus()
                    return PrivilegedHelperService.shared.isAuthorized
                },
                requestAuthorization: {
                    let res = await PrivilegedHelperService.shared.ensureAuthorizationForClosedDisplay()
                    return Self.mapHelperResult(res)
                },
                onStateChanged: { [weak self] in
                    self?.syncPublishedStateFromController()
                },
                onDriftMonitorSync: { [weak self] active in
                    self?.driftMonitor?.syncTimer(leaseActive: active)
                }
            ),
            onLaunchRegistry: PrivilegedHelperService.inFlightPmsetRegistry
        )
        driftMonitor = ClamshellSleepDriftMonitor(
            dependencies: .init(
                isLeaseActive: { [weak self] in
                    self?.sleepController.leaseArbiter.effectiveDisableSleep ?? false
                },
                isReconcileRunning: { [weak self] in
                    self?.sleepController.isOperationRunning ?? false
                },
                isAwaitingAuthorization: { [weak self] in
                    self?.needsClosedDisplayAuthorization ?? false
                },
                isSystemSleeping: { [weak self] in
                    self?.sleepController.isSystemSleeping ?? false
                },
                readSystemSleepDisabled: {
                    await PrivilegedHelperService.readSystemSleepDisabled(timeout: 2.0)
                },
                ensureCrashGuardArmed: { [weak self] in
                    _ = self?.crashGuard.arm(scope: .selector12AndPmset)
                },
                healDetectedDrift: { [weak self] in
                    guard let self else { return false }
                    Self.log.notice(
                        "Detected external drift (SleepDisabled=0 while lease active); re-applying pmset disablesleep 1"
                    )
                    return await self.sleepController.healDetectedExternalDrift()
                }
            )
        )
    }

    private func executePmsetFromController(
        disableSleep: Bool,
        promptIfNeeded: Bool,
        recordError: Bool
    ) async -> Result<Void, ClamshellPmsetError> {
        let shouldProceed: (@MainActor () -> Bool)? = disableSleep ? { @MainActor [weak self] in
            self?.sleepController.canStartSleepDisableOn ?? false
        } : nil
        let expectedEpoch = disableSleep ? sleepController.activeDispatchOnEpoch : nil
        let result = await PrivilegedHelperService.shared.execute(
            .setSleepDisabled(disableSleep),
            promptIfNeeded: promptIfNeeded,
            recordError: recordError,
            shouldProceed: shouldProceed,
            expectedOnEpoch: expectedEpoch
        )
        return Self.mapHelperResult(result)
    }

    private func syncPublishedStateFromController() {
        clamshellSleepDisabled = sleepController.clamshellSleepDisabled
        if isSystemSleepDisabled != sleepController.isSystemSleepDisabled {
            isSystemSleepDisabled = sleepController.isSystemSleepDisabled
        }
        if needsClosedDisplayAuthorization != sleepController.needsClosedDisplayAuthorization {
            needsClosedDisplayAuthorization = sleepController.needsClosedDisplayAuthorization
        }
        if lastClosedDisplayError != sleepController.lastClosedDisplayError {
            lastClosedDisplayError = sleepController.lastClosedDisplayError
        }
    }

    private static func mapHelperResult(
        _ result: Result<Void, PrivilegedHelperError>
    ) -> Result<Void, ClamshellPmsetError> {
        switch result {
        case .success:
            return .success(())
        case let .failure(error):
            if error == .authorizationCancelled {
                return .failure(.authorizationCancelled)
            }
            if PrivilegedHelperService.isMissingAuthorizationError(error) {
                return .failure(.notAuthorized)
            }
            return .failure(.executionFailed(error.localizedDescription))
        }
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
        sleepController.setSmartDummyLease(disableClamshellSleep)
    }

    /// Updates Keep Awake's closed-display lease (`pmset -a disablesleep 1/0` + Selector 12).
    /// Pass `promptIfNeeded: true` ONLY on explicit user activation; background/startup/power
    /// events MUST keep `promptIfNeeded: false` to avoid unexpected admin password prompts.
    func setKeepAwakeClamshellLease(_ active: Bool, promptIfNeeded: Bool = false) {
        sleepController.setKeepAwakeLease(active, promptIfNeeded: promptIfNeeded)
    }

    /// Triggers a debounced, non-reentrant check against live `pmset -g` to heal external
    /// `SleepDisabled` drift while a closed-display lease is active (never prompts for auth).
    func verifySystemSleepDisabledIfNeeded() {
        driftMonitor?.scheduleEventCheck()
    }

    /// Explicitly triggers one-time administrator authorization and activates Closed-Display Mode.
    func authorizeClosedDisplayMode() {
        guard sleepController.leaseArbiter.effectiveDisableSleep else {
            _ = PrivilegedHelperService.shared.installAuthorization()
            return
        }
        sleepController.authorizeClosedDisplayMode()
    }

    /// Called by `PrivilegedHelperService` after authorization is installed/updated/removed.
    func handleAuthorizationUpdated() {
        sleepController.handleAuthorizationUpdated()
    }

    /// Restores `pmset -a disablesleep 0` and verifies `SleepDisabled == 0` via `pmset -g` before
    /// sudoers removal. Returns `.failure` if restoration cannot be confirmed so sudoers stays intact.
    func prepareForAuthorizationRemoval() async -> Result<Void, PrivilegedHelperError> {
        driftMonitor?.stop()
        let result = await sleepController.prepareForAuthorizationRemoval()
        switch result {
        case .success:
            return .success(())
        case let .failure(error):
            return .failure(.executionFailed(exitCode: -1, message: error.userFacingMessage))
        }
    }

    /// Releases the authorization-removal barrier after sudoers uninstall finishes or aborts.
    func finishAuthorizationRemoval(succeeded: Bool) {
        sleepController.finishAuthorizationRemoval(succeeded: succeeded)
    }

    /// Clears Keep Awake's lease immediately during app shutdown prior to synchronous teardown.
    func clearKeepAwakeLeaseForShutdown() {
        sleepController.clearKeepAwakeLeaseForShutdown()
    }

    /// Re-asserts Selector 12 synchronously on hotplug/clamshell callbacks while armed.
    func reinforceIfArmed() {
        _ = sleepController.reinforceSelector12IfArmed()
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
        guard !clamshellSleepDisabled && !sleepController.leaseArbiter.effectiveDisableSleep else { return }
        sleepController.resetStaleSelector12IfNeeded()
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
            || markerStore.markerExists()
        guard managed, !sleepController.leaseArbiter.effectiveDisableSleep else { return }
        orphanRecoveryTask?.cancel()
        orphanRecoveryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let restored = await self.sleepController.recoverOrphanedSleepDisabled()
            if restored {
                Self.log.notice("Startup orphaned pmset disablesleep verification/recovery completed")
            }
            self.orphanRecoveryTask = nil
        }
    }

    /// Releases ONLY Smart Dummy's power assertions and Smart Dummy's clamshell lease without
    /// disturbing Keep Awake's active closed-display lease.
    func releaseSmartDummy() {
        releaseSmartDummyAssertions()
        sleepController.setSmartDummyLease(false)
    }

    /// R4-6: Reversible pre-termination sleep safety pause invoked from `applicationShouldTerminate`.
    /// Restores `SleepDisabled=0` and Selector 12 `0` and releases assertions WITHOUT removing
    /// `IORegisterForSystemPower` observers or permanently sealing, so a cancelled quit recovers 100%.
    @discardableResult
    func prepareForTermination() -> Bool {
        driftMonitor?.stop()
        orphanRecoveryTask?.cancel()
        orphanRecoveryTask = nil
        releaseSmartDummyAssertions()
        return sleepController.prepareForTermination(
            drainTimeout: 0.6,
            pmsetTimeout: 1.5,
            readbackTimeout: 1.0
        )
    }

    /// R4-6: Rolls back `prepareForTermination()` when `applicationShouldTerminate` cancels quit.
    func resumeAfterCancelledTermination() {
        sleepController.resumeAfterCancelledTermination()
    }

    /// Synchronous irreversible teardown called on committed app termination. Idempotent and bounded;
    /// verifies `SleepDisabled == 0` via locked OFF + readback and preserves CrashGuard if unconfirmed.
    func shutdown() {
        driftMonitor?.stop()
        orphanRecoveryTask?.cancel()
        orphanRecoveryTask = nil
        releaseSmartDummyAssertions()

        let confirmed = sleepController.finalizeShutdown(
            drainTimeout: 0.6,
            pmsetTimeout: 1.5,
            readbackTimeout: 1.0
        )
        if confirmed {
            Self.log.notice("Restored and verified SleepDisabled=0 synchronously during shutdown")
        } else {
            Self.log.error("Could not confirm SleepDisabled=0 during shutdown; leaving CrashGuard armed for Pipe-EOF recovery")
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
            let shouldVeto = sleepController.leaseArbiter.effectiveDisableSleep
                || clamshellSleepDisabled
                || (shouldPreArmClamshellOnACWake?() == true)
            if shouldVeto {
                _ = sleepController.reinforceSelector12IfArmed()
                if displaySleepAssertionHeld {
                    tickleDisplayWake(force: true)
                }
                IOCancelPowerChange(sysPowerConn, notifID)
            } else {
                IOAllowPowerChange(sysPowerConn, notifID)
            }
        case kIOMessageSystemWillSleepCode:
            // P1-2: Freeze drift monitor and block new ON transitions while entering sleep.
            sleepController.handleSystemWillSleep()
            IOAllowPowerChange(sysPowerConn, notifID)
        case kIOMessageSystemWillPowerOnCode:
            sleepController.handleSystemHasPoweredOn()
            preArmForWakeIfNeeded()
        case kIOMessageSystemHasPoweredOnCode:
            sleepController.handleSystemHasPoweredOn()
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
        guard sleepController.leaseArbiter.effectiveDisableSleep || clamshellSleepDisabled || smartDummyPreArm else { return }
        _ = sleepController.reinforceSelector12IfArmed()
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

    @discardableResult
    private func setRootDomainClamshellSleepDisabled(_ disableSleep: Bool) -> Bool {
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
                return true
            }
            IOServiceClose(rootDomainConn)
            rootDomainConn = IO_OBJECT_NULL
        }
        return false
    }
}
