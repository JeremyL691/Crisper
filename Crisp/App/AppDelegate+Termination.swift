import AppKit
import Foundation

extension AppDelegate {
    /// R3-6 / R4-6 / R6-2: Pre-quit safety gate executed BEFORE `applicationWillTerminate` can tear down
    /// Smart Dummy. Fast path terminates immediately when no in-flight display transaction or rescue is
    /// required. Whenever an in-flight disconnect/softReconnect/hold or physical rescue IS needed,
    /// returns `.terminateLater` and runs asynchronously on `@MainActor` so main-thread Smart Dummy
    /// hold release callbacks never deadlock, then replies to `NSApplication` with `true` or `false`.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if isEvaluatingTermination {
            return .terminateLater
        }
        PhysicalDisplayToggleService.shared.pauseDisconnectsForTermination()
        KeepAwakeService.shared.prepareForTermination()
        _ = ClamshellGuardService.shared.prepareForTermination()

        guard PhysicalDisplayToggleService.shared.needsQuitPhysicalDisplayRescue else {
            KeepAwakeService.shared.shutdown()
            ClamshellGuardService.shared.shutdown()
            return .terminateNow
        }

        isEvaluatingTermination = true
        Task { @MainActor [weak self] in
            defer { self?.isEvaluatingTermination = false }
            let decision = await AppShouldTerminateCoordinator.evaluateAsync(.init(
                prepareKeepAwake: {},
                prepareClamshellGuard: {},
                needsPhysicalRescue: { true },
                waitAndRescuePhysicalDisplay: {
                    await PhysicalDisplayToggleService.shared.waitAndRestoreAtLeastOnePhysicalDisplay(
                        timeout: 1.5,
                        verifyTimeout: 1.5
                    )
                },
                finalizeKeepAwake: { KeepAwakeService.shared.shutdown() },
                finalizeClamshellGuard: { ClamshellGuardService.shared.shutdown() },
                resumeAfterCancel: {
                    PhysicalDisplayToggleService.shared.resumeDisconnectsAfterCancelledTermination()
                    ClamshellGuardService.shared.resumeAfterCancelledTermination()
                    KeepAwakeService.shared.resumeAfterCancelledTermination()
                    VirtualDisplayService.shared.evaluateNow(reason: "TerminationCancelled")
                },
                onRescueFailed: {
                    Self.log.error("Quit cancelled: could not verify an online physical display; keeping Smart Dummy active")
                    DispatchQueue.main.async {
                        Self.presentQuitCancelledAlert()
                    }
                }
            ))
            sender.reply(toApplicationShouldTerminate: decision == .terminateNow)
        }
        return .terminateLater
    }

    private static func presentQuitCancelledAlert() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Crisper stayed open to keep your display active")
        alert.informativeText = String(
            localized: "No physical display could be confirmed online yet. Reconnect one before quitting to avoid a black screen."
        )
        alert.runModal()
    }

    func applicationWillTerminate(_ notification: Notification) {
        signalSources.forEach { $0.cancel() }
        signalSources.removeAll()
        controlServer.stop()
        for obs in wakeObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        BrightnessKeyService.shared.stop()
        CleaningModeService.shared.stopAll()
        SystemMonitorService.shared.shutdown()
        // Drop EDR overlays and restore SDR on externals Crisp switched to HDR,
        // so no monitor is left bright with no boost and no DDC control.
        BrightnessBoostService.shared.prepareForTermination()
        // GammaService already handles CGDisplayRestoreColorSyncSettings via willTerminateNotification observer.
        // R2-6 / R3-6: KeepAwake & ClamshellGuard shutdowns are idempotent (already run in
        // applicationShouldTerminate on normal quit, and still run first on forced termination).
        let physicalOnline = AppTerminationSequence.run(
            shutdownKeepAwake: { KeepAwakeService.shared.shutdown() },
            shutdownClamshellGuard: { ClamshellGuardService.shared.shutdown() },
            teardownMirrors: { MirroredModeService.shared.teardownAll() },
            restorePhysicalDisplay: {
                PhysicalDisplayToggleService.shared.restoreAtLeastOnePhysicalDisplaySync(
                    timeout: 1.5,
                    verifyTimeout: 1.5
                )
            },
            shutdownVirtualDisplay: { VirtualDisplayService.shared.shutdown() }
        )
        if !physicalOnline {
            Self.log.error("quit rescue did not confirm an online physical display; skipped proactive Smart Dummy teardown")
        }
    }
}
