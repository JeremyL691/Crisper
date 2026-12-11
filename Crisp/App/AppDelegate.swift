import AppKit
import SwiftUI
import CoreGraphics
import ApplicationServices
import Combine
import os.log

/// Borderless key-capable panel for the menu bar UI (see CrispApp.swift for why
/// AppDelegate owns it instead of MenuBarExtra). All resize animation lives in
/// PanelCanvas (docs/panel-resize.md); the panel itself is just the shell.
final class MenuPanel: NSPanel {
    var onCancel: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { onCancel?() }
}

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    static let log = Logger(subsystem: "com.crisper.app", category: "app")
    private var wakeObservers: [NSObjectProtocol] = []
    /// Coalesces the wake chain: a full system wake posts didWake and
    /// screensDidWake both, and one pass covers both.
    private var wakeTask: Task<Void, Never>?
    /// Set by didWake only, never by screensDidWake: the True Tone re-assert below is
    /// for a full system wake, where the external is still training its link when
    /// macOS computes True Tone (issue #131); a display sleep never has that.
    private var fullWakePending = false
    private var screenObserver: NSObjectProtocol?
    /// Debounces panel re-anchoring across the storm of screen-param changes a
    /// display connect/disconnect fires (see screenObserver).
    private var repositionWorkItem: DispatchWorkItem?
    private var clickMonitor: Any?
    private var clickInterceptor: Any?
    // The NSMenu currently tracking (a SwiftUI Menu / context menu), captured so an
    // outside-panel click can cancel it the way native menus dismiss on click-away.
    private var trackingMenu: NSMenu?

    // Declared above `displayManager` on purpose: stored-property initializers run
    // in declaration order, and DisplayManager() reads persisted keys during init
    // (reapplySavedModeIfNeeded etc.), so Crisp import and migration must complete first.
    private let _crispImported = AppDelegate.importCrispDefaultsIfNeeded()
    private let _defaultsMigrated = AppDelegate.migrateLegacyDefaultsNamespace()

    let displayManager = DisplayManager()
    private lazy var controlServer = CrispControlServer(displayManager: displayManager)
    private lazy var advancedSettings = AdvancedSettingsWindowController(displayManager: displayManager)
    private var statusItem: NSStatusItem?
    /// Whether the OSD banner is asking for the menu bar item to be lit. The
    /// open panel asks for the same light, so both are read together.
    private var bannerLightsStatusItem = false
    private var keepAwakeItem: KeepAwakeStatusItem?
    private var statusItemCancellables = Set<AnyCancellable>()
    private var lastStatusRender: StatusItemRenderState?
    private var lastStatusLayoutKey: StatusItemLayoutKey?
    private var lastStatusItemLength: CGFloat?
    private var statusBarMetricView: StatusBarMetricView?
    private var signalSources: [DispatchSourceSignal] = []
    private var panel: MenuPanel?
    /// Pure state machine governing open/close visibility, fade-completion
    /// generation checks, and sleep/display-reconfig surface renewal. Closed
    /// panels are ordered out after fade-out so WindowServer never retains a
    /// stale compositor surface across display hotplugs or Smart Dummy teardown.
    private var panelLifecycle = PanelLifecycleState()
    private var isPanelShown: Bool { panelLifecycle.isShown }
    /// Guards `windowDidResignKey` while an open panel temporarily orders out
    /// and back in during a display-reconfiguration or wake surface renewal.
    private var isRenewingPanelSurface = false
    /// Fallback timer in case macOS 27's private `_requestExpandedInterfaceSession`
    /// never invokes `statusItem(_:didBegin:)`.
    private var sessionFallbackWorkItem: DispatchWorkItem?
    /// Mirrors external state changes (Control Center, brightness keys, other
    /// apps) into the sliders while the panel is open. Started by showPanel,
    /// cancelled by closePanel.
    private var externalStatePollTask: Task<Void, Never>?

    /// Called after wake-from-sleep; wired in setupStartupBehavior.
    var onWake: (() -> Void)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Prevent duplicate launch via an exclusive file lock. Unlike consulting
        // NSWorkspace (whose entries linger during teardown and race with fast
        // relaunches), flock is released by the kernel the moment a process dies.
        let lockPath = NSTemporaryDirectory() + "crisper.lock"
        let lockFD = open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        if lockFD == -1 || flock(lockFD, LOCK_EX | LOCK_NB) != 0 {
            if lockFD >= 0 { close(lockFD) }
            exit(0)
        }
        // The descriptor stays open for the app's lifetime to hold the lock.
        installTerminationSignalHandlers()

        do {
            try controlServer.start()
        } catch {
            Self.log.error("Could not start local control socket: \(error.localizedDescription, privacy: .public)")
        }

        // Route brightness keys to the display under the cursor, but only if
        // Accessibility is already granted: creating the tap surfaces the OS
        // prompt. New users opt in via the Brightness Keys toggle. (jv1b)
        if AXIsProcessTrusted() {
            BrightnessKeyService.shared.start()
        } else {
            // AXIsProcessTrusted() can read false right after launch even when
            // access is already granted (upgrade zombie, #57). Re-check at 1 s
            // and 3 s and arm if true; start() is idempotent.
            Self.log.notice("Accessibility not trusted at launch, key tap not started; re-checking at 1 s and 3 s")
            for delay in [1.0, 3.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    if AXIsProcessTrusted() {
                        BrightnessKeyService.shared.start()
                    } else if delay == 3.0 {
                        Self.log.notice("Accessibility still not trusted after 3 s, brightness keys stay off until armed from the panel")
                    }
                }
            }
        }

        // Register all global shortcuts (preset shortcuts + Toggle HiDPI, issue #61).
        // Carbon hotkey: needs no Accessibility grant, so no gating like above.
        HotkeyService.shared.syncRegistrations()

        // Touch the singleton so auto-brightness polling starts at launch; otherwise
        // it only starts the first time the menu panel is opened (its only other ref).
        _ = AutoBrightnessService.shared
        // Built here rather than at first use so its init runs on every launch: it
        // drops the orphaned saved-resolution key.
        _ = ResolutionService.shared

        // Re-establish Extra Brightness (EDR upscaling) for displays whose
        // toggle is persisted on. Deferred a beat so DisplayManager's initial
        // display list is populated.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            BrightnessBoostService.shared.reapplyAll()
        }

        DisplayColorModeService.shared.restoreAtLaunchIfNeeded(using: displayManager)

        // Record every display's mode as the screens go down, so the wake passes
        // below can put back what macOS moved and nothing else. Both notifications:
        // a display idle timeout posts screensDidSleep with no system sleep at all.
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification] {
            wakeObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                // Delivered on `queue: .main`, so the main actor is current.
                MainActor.assumeIsolated {
                    ResolutionService.shared.snapshotModesForSleep()
                    self?.handlePanelForSleep()
                }
            })
        }

        // screensDidWake counts as much as didWake: displays that sleep on their
        // own (display idle timeout, Mac stays awake) come back with the transfer
        // table reset, and no didWake ever fires to restore it (issue #82).
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            wakeObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    if name == NSWorkspace.didWakeNotification { self?.fullWakePending = true }
                    self?.onWake?()
                }
            })
        }

        setupStartupBehavior()
        SystemMonitorService.shared.start()
        setupStatusItem()

        // Re-anchor and renew an open panel (or flush a lingering mid-fade window)
        // when screens change: display hotplugs and Smart Dummy teardown can detach
        // an ordered-in window from WindowServer's physical display scanout.
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleScreenParametersChanged()
            }
        }

        // A SwiftUI `Menu` opens an AppKit menu in its own window outside the panel
        // frame. Suppress the panel's outside-click/resign-key dismissal while any
        // menu tracks, so a spilled-over click doesn't close the panel underneath it.
        NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main
        ) { [weak self] note in
            // Posted on the main queue, and a menu never leaves the main thread. The
            // compiler cannot see that through the notification, so it reads the hop
            // below as a race without this.
            nonisolated(unsafe) let menu = note.object as? NSMenu
            Task { @MainActor in
                PanelOpenGuard.isMenuTracking = true
                self?.trackingMenu = menu
            }
        }
        NotificationCenter.default.addObserver(
            forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                // Outlast the outside-click monitor's own async main-actor hop
                // (which fired on the item's mouse-down) so it still sees tracking.
                try? await Task.sleep(nanoseconds: 150_000_000)
                PanelOpenGuard.isMenuTracking = false
                self?.trackingMenu = nil
            }
        }

        // Pre-warm the panel while hidden so the first open, like every reopen,
        // appears at its final settled size. Warm on the next runloop turn (<16ms,
        // before the icon is clickable), not a timer, so a click can't land mid-warm.
        DispatchQueue.main.async { [weak self] in
            self?.warmPanel()
        }

        // Initialize the local UpdateService stub (bundle version metadata only;
        // automatic updates are disabled in Crisper).
        _ = UpdateService.shared

        // Recover from any prior crash/SIGKILL that left kernel clamshell sleep disabled,
        // then start Keep Awake and the Smart Dummy power/topology monitor, and clean up
        // any orphaned pmset disablesleep 1 left behind if no lease is active.
        ClamshellGuardService.shared.start()
        ClamshellGuardService.shared.resetStaleDisableIfNeeded()
        KeepAwakeService.shared.startMonitoring()
        VirtualDisplayService.shared.startMonitoring()
        ClamshellGuardService.shared.recoverOrphanedSleepDisabledIfNeeded()
    }

    private func installTerminationSignalHandlers() {
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler {
                MainActor.assumeIsolated {
                    NSApp.terminate(nil)
                }
            }
            source.resume()
            signalSources.append(source)
        }
    }

    /// One-shot re-sync of everything that can drift while the panel is closed
    /// (Dark Mode/True Tone, DDC brightness changed externally). Reads run off
    /// the main thread; called at the click in showPanel.
    private func refreshExternalState() {
        CoreBrightnessService.shared.refresh()
        for display in displayManager.displays {
            Task { await BrightnessService.shared.refreshBrightness(for: display) }
        }
    }

    private func pollExternalState() {
        guard isPanelShown, let p = panel, p.isVisible, p.alphaValue > 0 else { return }
        // Don't fight the user's own adjustments (or busy the DDC bus mid-drag).
        if let last = BrightnessService.shared.lastManualAdjustDate,
           Date().timeIntervalSince(last) < 3 { return }
        CoreBrightnessService.shared.refresh()
        let autoBrightnessOn = AutoBrightnessService.shared.isEnabled
        for display in visibleDisplays() {
            // Skip any display something else is actively driving (issue #12 follow-up).
            if display.isBuiltin || autoBrightnessOn { continue }
            Task { await BrightnessService.shared.refreshBrightness(for: display) }
        }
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
        // Unmirror before the virtual displays die, so no panel is left showing
        // a mirror of a display that just vanished.
        MirroredModeService.shared.teardownAll()
        KeepAwakeService.shared.shutdown()
        // Ensure at least one physical display is online before Smart Dummy tears down,
        // preventing a persistent zero-display blackout after quit.
        PhysicalDisplayToggleService.shared.restoreAtLeastOnePhysicalDisplaySync()
        VirtualDisplayService.shared.shutdown()
        ClamshellGuardService.shared.shutdown()
    }

    // MARK: - Startup behavior

    private func setupStartupBehavior() {
        // Launch must never touch display state the user didn't ask for: no
        // automatic arrange-external-above-builtin.
        onWake = { [weak self] in
            guard let self, self.wakeTask == nil else { return }
            let dm = self.displayManager
            self.wakeTask = Task { @MainActor [weak self] in
                defer {
                    self?.wakeTask = nil
                    self?.fullWakePending = false
                }
                // Give WindowServer 2 seconds to stabilize after wake before
                // touching display state.
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                // The refresh also re-disconnects any display macOS re-enabled on wake:
                // it runs reconcile, which puts a remembered disconnect back.
                dm.refreshDisplays()
                self?.reconcilePanelSurfaceAfterWake()
                try? await Task.sleep(nanoseconds: 500_000_000)
                // WindowServer keeps settling for seconds after wake: ICC restore and
                // link retraining can clobber a freshly applied transfer table (#25).
                // Three passes with increasing delays; services reapply state as needed.
                for delay: UInt64 in [0, 4_000_000_000, 8_000_000_000] {
                    try? await Task.sleep(nanoseconds: delay)
                    for display in dm.displays {
                        // Apply software brightness factor first so GammaService
                        // can read the up-to-date factor when it re-applies its formula.
                        BrightnessService.shared.reapplySoftwareBrightnessIfNeeded(for: display)
                        GammaService.shared.reapplyIfNeeded(for: display)
                        // Re-apply any custom resolution that macOS may have reset on wake
                        DisplayColorModeService.shared.restoreAfterWakeIfNeeded(for: display)
                    }
                    // Once an external is back after a full wake, toggle True Tone so macOS
                    // recomputes it with that display present (issue #131). Once per wake,
                    // at the first pass that lists an external.
                    if self?.fullWakePending == true, dm.displays.contains(where: { !$0.isBuiltin }) {
                        self?.fullWakePending = false
                        if CoreBrightnessService.shared.reassertTrueTone() {
                            Self.log.notice("True Tone re-asserted after wake with an external display back (issue #131)")
                        }
                    }
                }
                // Re-establish EDR boost overlays (Metal drawables and HDR
                // mode may not survive sleep).
                BrightnessBoostService.shared.reapplyAll()
                self?.reconcilePanelSurfaceAfterWake()
            }
        }
    }

    // MARK: - Status item + panel

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        // Action stays wired for accessibility (AXPress); real clicks are
        // intercepted below and never reach the button.
        item.button?.target = self
        item.button?.action = #selector(togglePanel)
        // NSStatusBarButton's own click tracking fights a persistent while-panel-open
        // highlight: intercept clicks before the button sees them and swallow the
        // event, so showPanel/closePanel own the highlight. Cmd-clicks pass through.
        // With an expanded interface session (macOS 27) the system owns the left
        // click and its light; a right click asks for the same session (togglePanel).
        clickInterceptor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self,
                  let button = self.statusItem?.button,
                  event.window === button.window,
                  !event.modifierFlags.contains(.command) else { return event }
            if self.usesStatusItemSession, event.type == .leftMouseDown { return nil }
            self.togglePanel()
            return nil
        }
        statusItem = item
        #if compiler(>=6.4)
        if #available(macOS 27.0, *) { item.expandedInterfaceDelegate = self }
        #endif
        wireStatusItemAppearance()
        if #available(macOS 26.0, *) {
            OSDBannerService.shared.statusItem = item
            OSDBannerService.shared.setHighlight = { [weak self] lit in
                guard let self else { return }
                self.bannerLightsStatusItem = lit
                self.refreshStatusItemLight()
            }
            // The banner's own track, dragged with the pointer, goes to the
            // same services the keys use.
            OSDBannerService.shared.onSlide = { [weak self] displayID, image, fraction in
                guard let display = self?.displayManager.displays.first(where: { $0.displayID == displayID })
                else { return }
                switch image {
                case .volume, .mute:
                    VolumeService.shared.setVolume(fraction * 100, for: display)
                case .brightness, .eject:
                    let target = fraction * display.maxBrightness
                    display.brightness = target
                    Task { await BrightnessService.shared.setBrightness(target, for: display) }
                }
            }
        }

        keepAwakeItem = KeepAwakeStatusItem()
    }

    private var isWarmed = false

    /// Split-canvas resize engine and the shared section state (docs/panel-resize.md).
    private let canvas = PanelCanvas()
    private let sectionState = PanelSectionState()
    private var canvasCancellables = Set<AnyCancellable>()
    /// Identity of the block list currently built; rebuilt when it changes
    /// (displays connect/disconnect/reorder).
    private var blocksSignature = ""

    private func warmPanel() {
        let p = panel ?? makePanel()
        panel = p
        guard !isWarmed else { return }
        isWarmed = true
        // Static-window architecture (docs/panel-resize.md): the window never
        // resizes mid-animation; the shell inside it animates as pure layer
        // work, with the shadow as a CALayer twin resizing in the same commit.
        let windowW = canvas.width + canvas.sideMargin * 2
        let root = PanelRootView(frame: NSRect(x: 0, y: 0, width: windowW, height: 480))
        let shadow = NSView(frame: .zero)
        let shadowLayer = CALayer()
        shadowLayer.masksToBounds = false
        // Shadow twin: outset, calibrated border and alpha (PanelCanvas sets the
        // rest per flight). See docs/panel-resize.md (Shadow twin).
        shadowLayer.borderWidth = 2
        shadowLayer.borderColor = NSColor.black.withAlphaComponent(0.29).cgColor
        shadowLayer.cornerRadius = 17
        // Knockout mask removes the shadow's interior so the glass backdrop
        // never samples it. See docs/panel-resize.md (Shadow twin).
        let knockout = CAShapeLayer()
        knockout.fillRule = .evenOdd
        shadowLayer.mask = knockout
        shadow.layer = shadowLayer
        shadow.wantsLayer = true
        // Set through the view API (AppKit syncs shadow -> layer only on a
        // display pass); shadowPath stays explicit so per-tick resizes stay
        // cheap. See docs/panel-resize.md (Shadow twin).
        let menuShadow = NSShadow()
        menuShadow.shadowColor = NSColor.black.withAlphaComponent(0.21)
        menuShadow.shadowBlurRadius = 8.5
        menuShadow.shadowOffset = NSSize(width: 0, height: -4)
        shadow.shadow = menuShadow
        root.addSubview(shadow)

        // Blocks live INSIDE a plain container, never as the window
        // contentView: as contentView, NSHostingView installs its own
        // window-sizing machinery that fights manual resizes.
        let shell = NSView(frame: NSRect(x: canvas.sideMargin, y: 0, width: canvas.width, height: 400))
        // Clip the whole container to the panel shape: the glass view's
        // square bounds otherwise peek past the rounded corners (double edge).
        shell.wantsLayer = true
        shell.layer?.cornerRadius = 16
        shell.layer?.masksToBounds = true
        // Flights redraw the native rim's white line as this border (width
        // toggled in PanelCanvas); the black line lives on the shadow twin.
        // See docs/panel-resize.md (Shadow twin).
        shell.layer?.borderColor = NSColor.white.withAlphaComponent(0.25).cgColor
        // macOS 26 Liquid Glass, the material Control Center panels use.
        let backdrop: NSView
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: shell.bounds)
            glass.cornerRadius = 16
            backdrop = glass
        } else {
            // Pre-Tahoe: .popover is the translucent grade native menus and
            // Control Center panels show on macOS 15.
            let material = NSVisualEffectView(frame: shell.bounds)
            material.material = .popover
            material.state = .active
            material.wantsLayer = true
            material.layer?.cornerRadius = 16
            material.layer?.masksToBounds = true
            backdrop = material
        }
        // Oversized fixed canvas glued to the shell top, clipped by the shell's
        // rounded mask: resizing the shell only MOVES the glass layer.
        let backdropHeight: CGFloat = 2200
        backdrop.frame = NSRect(x: 0, y: shell.bounds.height - backdropHeight,
                                width: canvas.width, height: backdropHeight)
        backdrop.autoresizingMask = [.minYMargin]
        shell.addSubview(backdrop)
        root.addSubview(shell)
        root.shell = shell
        root.onOutsideClick = { [weak self] in self?.closePanel() }

        p.setFrame(NSRect(x: 0, y: -4000, width: windowW, height: 480), display: false)
        p.contentView = root
        canvas.install(shell: shell, shadow: shadow, panel: p)
        canvas.shadowMask = knockout
        canvas.isShown = { [weak self] in self?.isPanelShown ?? false }
        // Off-screen anchor for the warm-up; openPanel sets the real one.
        canvas.setAnchor(topY: -4000, x: 0)
        rebuildBlocksIfNeeded(force: true)
        wireCanvasSubscriptions()

        // Bring the surface on screen invisibly once so every block completes its
        // first layout/draw pass (no first reveal is ever a first paint), then
        // order out so the closed panel holds no WindowServer surface while idle.
        p.alphaValue = 0
        p.ignoresMouseEvents = true
        p.orderFrontRegardless()
        canvas.prePaint()
        canvas.parkSpring()
        p.orderOut(nil)
    }

    /// Displays that get their own section, in panel order (screen the panel
    /// was opened on first, then builtin, then physical arrangement).
    private func visibleDisplays() -> [DisplayInfo] {
        let active = displayManager.activePanelDisplayID
        return displayManager.displays
            .filter { !VirtualDisplayService.shared.isVirtualDisplay($0.displayID) }
            .sorted {
                if ($0.displayID == active) != ($1.displayID == active) { return $0.displayID == active }
                if $0.isBuiltin != $1.isBuiltin { return $0.isBuiltin }
                let a = CGDisplayBounds($0.displayID), b = CGDisplayBounds($1.displayID)
                return a.minY != b.minY ? a.minY < b.minY : a.minX < b.minX
            }
    }

    /// Builds the block list when its identity changed (display set/order).
    /// Rebuild is a snap, not an animation; it only happens on discontinuous
    /// events (connect/disconnect, or a different screen on open).
    private func rebuildBlocksIfNeeded(force: Bool = false) {
        let vis = visibleDisplays()
        let signature = vis.map(\.displayUUID).joined(separator: "|")
        guard force || signature != blocksSignature else { return }
        blocksSignature = signature

        let dm = displayManager
        let state = sectionState
        func block<V: View>(_ id: String, isOpen: @escaping () -> Bool = { true },
                            @ViewBuilder _ content: () -> V) -> PanelBlock {
            PanelBlock(id: id, host: hostPanelBlock(id, content), isOpen: isOpen)
        }

        var blocks: [PanelBlock] = []
        for (index, display) in vis.enumerated() {
            let id = display.displayID
            let uuid = display.displayUUID
            let dhead = block("dhead-\(uuid)") {
                DisplayHeaderBlock(display: display, isFirst: index == 0, state: state)
            }
            dhead.liveInFlight = true   // display row chevron
            blocks.append(dhead)
            // Split so every dropdown is its own block: the canvas clips content
            // rendered once at natural height (the 120Hz fix; docs/panel-resize.md).
            // Each detail block paints its shaded band on the clip layer (banded).
            let modeC = DisplayModeController(display: display, displayManager: dm)
            let profC = DisplayProfileController(display: display)
            let detailOpen = { state.expandedDisplayIDs.contains(id) }
            func detail<V: View>(_ sub: String, isOpen: @escaping () -> Bool,
                                 live: Bool = false,
                                 @ViewBuilder _ content: () -> V) -> PanelBlock {
                detailBlock("\(sub)-\(uuid)", isOpen: isOpen, live: live, content)
            }
            blocks.append(detail("dgroup-picture", isOpen: detailOpen) {
                GroupHeaderBlock(title: "Picture")
            })
            blocks.append(detail("dres-head", isOpen: detailOpen, live: true) {
                ResolutionHeadBlock(controller: modeC, state: state)
            })
            blocks.append(detail("dres-body", isOpen: {
                detailOpen() && state.resolutionOpenIDs.contains(id)
            }) {
                ResolutionSliderBlock(controller: modeC, state: state)
            })
            blocks.append(detail("dres-all", isOpen: {
                detailOpen() && state.resolutionOpenIDs.contains(id)
                    && state.allResolutionsOpenIDs.contains(id)
            }) {
                ResolutionFullListBlock(controller: modeC)
            })
            blocks.append(detail("dref-head", isOpen: detailOpen, live: true) {
                RefreshHeadBlock(controller: modeC, state: state)
            })
            blocks.append(detail("dref-body", isOpen: {
                detailOpen() && state.refreshOpenIDs.contains(id)
            }) {
                RefreshListBlock(controller: modeC)
            })
            blocks += rotationBlocks(display, detailOpen: detailOpen)
            blocks.append(detail("dmode-tail", isOpen: detailOpen) {
                ModeTailBlock(controller: modeC)
            })
            blocks.append(detail("dgroup-color", isOpen: detailOpen) {
                GroupHeaderBlock(title: "Color")
            })
            blocks.append(detail("dprof-head", isOpen: detailOpen, live: true) {
                ProfileHeadBlock(controller: profC, state: state)
            })
            blocks.append(detail("dprof-body", isOpen: {
                detailOpen() && state.profileOpenIDs.contains(id)
            }) {
                ProfileBodyBlock(controller: profC)
            })
            blocks.append(detail("dimg-head", isOpen: detailOpen, live: true) {
                ImageHeadBlock(display: display, state: state)
            })
            blocks.append(detail("dimg-body", isOpen: {
                detailOpen() && state.imageOpenIDs.contains(id)
            }) {
                ImageBodyBlock(display: display, state: state)
            })
            blocks.append(detail("dmid", isOpen: detailOpen) {
                DetailMiddleBlock(display: display)
            })
            blocks.append(detail("dinput-head", isOpen: detailOpen, live: true) {
                InputHeadBlock(display: display, state: state)
            })
            blocks.append(detail("dinput-body", isOpen: {
                detailOpen() && state.inputOpenIDs.contains(id)
            }) {
                InputBodyBlock(display: display, state: state)
            })
            blocks.append(detail("dtail", isOpen: detailOpen) {
                DetailTailBlock(display: display)
            })
        }
        blocks.append(block("reconnect") { ReconnectDisplaysSection() })
        blocks.append(block("presets") { PresetListView() })
        blocks.append(block("effects") {
            ScreenEffectsView(onClosePanel: { [weak self] in self?.closePanel() })
        })
        let sysmonitor = block("sysmonitor", isOpen: { SettingsService.shared.showSystemMonitor }) {
            SystemMonitorView(state: state)
        }
        sysmonitor.liveInFlight = true
        blocks.append(sysmonitor)
        blocks.append(block("diskdetail", isOpen: {
            SettingsService.shared.showSystemMonitor && state.showDiskDetail
        }) {
            DiskDetailBlock(onClosePanel: { [weak self] in self?.closePanel() })
        })
        blocks.append(block("controlsDivider") { SectionDivider() })
        blocks += keepAwakeBlocks()
        blocks.append(block("smartdummy") {
            VirtualDisplayView()
        })
        blocks.append(block("update") { UpdateBlockView() })

        let footer = block("footer") {
            PanelFooterBlock(openSettings: { [weak self] in
                self?.closePanel()
                self?.advancedSettings.show()
            })
        }
        canvas.setBlocks(blocks, footer: footer)
        canvas.snapToTargets()
    }

    /// Everything that must drive the canvas: section state, the combined
    /// brightness preference, display list changes, and the deferred
    /// resolution-section expand after a soft-reconnect.
    private func wireCanvasSubscriptions() {
        sectionState.objectWillChange
            .sink { [weak self] _ in self?.canvas.requestApply() }
            .store(in: &canvasCancellables)
        // Light<->dark switched while the panel is open: re-tint the rim/shadow
        // live (Control Center / System Settings post this app-wide). The async
        // hop lets NSApp.effectiveAppearance settle to the new value first.
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.canvas.refreshAppearance() }
        }
        SettingsService.shared.$showVolumeSliders
            .dropFirst()
            .sink { [weak self] _ in self?.canvas.requestApply() }
            .store(in: &canvasCancellables)
        SettingsService.shared.$showSystemMonitor
            .dropFirst()
            .sink { [weak self] _ in self?.canvas.requestApply() }
            .store(in: &canvasCancellables)
        displayManager.$displays
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newDisplays in
                guard let self else { return }
                let validIDs = Set(newDisplays.map { $0.displayID })
                self.sectionState.retainDisplays(validIDs)
                self.rebuildBlocksIfNeeded()
                self.canvas.requestApply()
            }
            .store(in: &canvasCancellables)
        displayManager.$pendingResolutionExpandUUID
            .compactMap { $0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] uuid in
                // A smooth-scaling reconnect rebuilt this display's row collapsed;
                // re-expand its detail and reopen its Resolution section, so the
                // user lands back where they were.
                guard let self,
                      let d = self.displayManager.displays.first(where: { $0.displayUUID == uuid })
                else { return }
                self.sectionState.expandedDisplayIDs.insert(d.displayID)
                self.sectionState.resolutionOpenIDs.insert(d.displayID)
                // Consume the request (the compactMap above ignores the nil).
                DispatchQueue.main.async { self.displayManager.pendingResolutionExpandUUID = nil }
            }
            .store(in: &canvasCancellables)
        NotificationCenter.default.publisher(for: .crispPanelDidClose)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.sectionState.collapseAll() }
            .store(in: &canvasCancellables)
    }

    /// True while the pointer sits over Crisp's own status item: presses there
    /// are the click interceptor's to toggle, so the panel's auto-dismiss paths
    /// treat them as neither a dismissal nor a click-away.
    private var isPointerOverStatusItem: Bool {
        StatusItemHighlight.isPointerOver(statusItem?.button)
    }

    /// Lights the menu bar item while the panel or the banner is up. During an
    /// expanded interface session the system draws the light itself.
    private func refreshStatusItemLight() {
        StatusItemHighlight.apply((isPanelShown && !hasStatusItemSession) || bannerLightsStatusItem,
                                  to: statusItem?.button)
    }

    @objc private func togglePanel() {
        let windowVisible = panel?.isVisible ?? false
        switch panelLifecycle.handleToggle(windowVisible: windowVisible, usesSession: usesStatusItemSession) {
        case .close:
            closePanel()
        case .requestSession(let generation):
            if requestStatusItemSession() {
                scheduleSessionFallback(for: generation)
            } else {
                showPanel()
            }
        case .showDirectly:
            showPanel()
        }
    }

    /// Display the open panel was summoned on, by stable UUID (displayIDs are
    /// reassigned across a soft-reconnect); `preferOrigin` re-anchors here once
    /// that display is back online after migrating away.
    private var panelOriginDisplayUUID: String?

    private func displayUUID(for displayID: CGDirectDisplayID) -> String? {
        guard let cfUUID = CGDisplayCreateUUIDFromDisplayID(displayID) else { return nil }
        return CFUUIDCreateString(nil, cfUUID.takeRetainedValue()) as String
    }

    /// Anchors the panel under the status item on whatever screen it lives on.
    /// Guards against macOS 27 overflow parking (`y = -33`), missing button
    /// windows, and stale coordinates from removed monitors.
    private func positionPanel(_ p: MenuPanel, preferOrigin: Bool = false) {
        let nsScreens = NSScreen.screens
        let thickness = NSStatusBar.system.thickness
        let metrics = nsScreens.map {
            PanelScreenMetrics(
                displayID: $0.displayID,
                uuid: displayUUID(for: $0.displayID),
                frame: $0.frame,
                visibleFrame: $0.visibleFrame,
                menuBarThickness: thickness
            )
        }
        let btnWindow = statusItem?.button?.window
        let btnScreenIndex = btnWindow?.screen.flatMap { screen in nsScreens.firstIndex(where: { $0 === screen }) }
        let mainScreenIndex = NSScreen.main.flatMap { screen in nsScreens.firstIndex(where: { $0 === screen }) }
        let input = PanelAnchorInput(
            buttonFrame: btnWindow?.frame,
            buttonScreenIndex: btnScreenIndex,
            screens: metrics,
            mainScreenIndex: mainScreenIndex,
            mouseLocation: NSEvent.mouseLocation,
            preferOriginUUID: preferOrigin ? panelOriginDisplayUUID : nil,
            panelWidth: canvas.width,
            isMacOS27OrLater: SystemLook.isMacOS27OrLater
        )
        guard let anchor = PanelAnchorGeometry.resolve(input) else { return }
        displayManager.activePanelDisplayID = anchor.displayID
        PanelMetrics.maxContentHeight = anchor.maxContentHeight
        canvas.setAnchor(topY: anchor.topY, x: anchor.x)
        canvas.snapToTargets()
    }

    private func showPanel() {
        sessionFallbackWorkItem?.cancel()
        sessionFallbackWorkItem = nil
        // Content stays alive across opens (warm is a no-op after the first
        // call) so nothing mounts at open time; per-open state refresh runs below.
        warmPanel()
        guard let p = panel else { return }
        let plan = panelLifecycle.beginShow(windowVisible: p.isVisible)

        // Kicks the refresh of everything that can drift while closed, NOW at
        // the click: reads run off the main thread and land during the fade-in,
        // so sliders are correct once the panel is readable.
        refreshExternalState()

        // Native menus appear at full size with all content visible at once;
        // only size changes AFTER opening animate.
        positionPanel(p)
        // The display order can differ per open (panel-screen-first sort);
        // rebuild happens hidden, before ordering in and fading.
        rebuildBlocksIfNeeded()
        // Remember where this open happened (fresh each open; the menu bar the
        // user clicked is the anchor, not wherever a previous open ended up).
        panelOriginDisplayUUID = displayManager.activePanelDisplayID.flatMap { displayUUID(for: $0) }

        // Re-applies appearance-tied rim/shadow before becoming visible: colors
        // are otherwise only refreshed on a flight, so first open or a mode
        // switch would show the wrong rim until an expansion fixed it.
        canvas.refreshAppearance()

        p.ignoresMouseEvents = false
        if plan.needsOrderIn {
            p.alphaValue = 0
            p.orderFrontRegardless()
            p.displayIfNeeded()
        } else {
            p.orderFrontRegardless()
        }
        // Retarget after ordering in so panel.screen is resolved on the live display.
        canvas.retargetLinkIfNeeded()
        canvas.wakeSpring()
        p.makeKey()
        // Brief ease-out fade masks Liquid Glass materialize bloom on fresh
        // order-in and smoothly reverses an in-flight close fade on reopen.
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = plan.appearDuration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            p.animator().alphaValue = 1
        }
        SystemMonitorService.shared.setPanelVisible(true)
        // The panel carries brightness and volume on its own sliders, so the
        // OSD stays away while it is open.
        BrightnessHUDService.shared.suppressed = true
        // Native items keep the menu bar button lit while their panel is open.
        refreshStatusItemLight()

        // Re-sync views that mirror live external state (e.g. the system auto-brightness
        // toggle) on every open; the panel content mounts once, so their .onAppear
        // won't re-fire here.
        NotificationCenter.default.post(name: .crispPanelDidOpen, object: nil)
        // Re-arm the brightness key tap if Accessibility permission was granted since launch.
        if AXIsProcessTrusted() { BrightnessKeyService.shared.start() }

        // Re-probes DDC volume for externals that haven't answered yet: the
        // connect-time probe can land in the post-link-training garbage window,
        // and nothing else retries. A success is remembered so this stops firing.
        for display in visibleDisplays() where !display.isBuiltin && !display.volumeSupported {
            VolumeService.shared.refreshVolume(for: display)
        }

        PanelOpenGuard.openedAt = Date()

        // Mirror changes made elsewhere while the panel stays open (the
        // click-time refresh above covered the open itself). Cancelled on
        // close: a hidden panel needs no heartbeat.
        if externalStatePollTask == nil {
            externalStatePollTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    self?.pollExternalState()
                }
            }
        }

        if clickMonitor == nil {
            clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.panel != nil else { return }
                    // Don't dismiss for our own admin auth dialog, an in-panel alert,
                    // or a tracking menu: an outside-panel click there cancels the
                    // MENU (below), not the panel. Excludes the shadow margins.
                    let visible = self.canvas.visibleScreenFrame()
                    if PanelOpenGuard.isMenuTracking {
                        if !visible.contains(NSEvent.mouseLocation) {
                            self.trackingMenu?.cancelTracking()
                        }
                        return
                    }
                    if PanelOpenGuard.suppressAutoDismiss
                        || PanelOpenGuard.isConfirmationActive { return }
                    // Global monitors normally fire only for clicks in other apps, but the
                    // dark-mode crossfade's snapshot overlay intercepts every click too.
                    // Close only when the cursor is genuinely outside the panel or status item.
                    if visible.contains(NSEvent.mouseLocation) { return }
                    // During a session the menu bar takes the click on the item and
                    // leaves ending the session to the app (#236).
                    if self.isPointerOverStatusItem, !self.hasStatusItemSession { return }
                    self.closePanel()
                }
            }
        }
    }

    private func closePanel(animated: Bool = true) {
        repositionWorkItem?.cancel()
        repositionWorkItem = nil
        sessionFallbackWorkItem?.cancel()
        sessionFallbackWorkItem = nil
        guard let p = panel, let plan = panelLifecycle.beginClose(animated: animated) else { return }
        SystemMonitorService.shared.setPanelVisible(false)
        endStatusItemSession()
        BrightnessHUDService.shared.suppressed = false
        // The banner may be up, and it holds the same light.
        refreshStatusItemLight()
        canvas.parkSpring()
        externalStatePollTask?.cancel()
        externalStatePollTask = nil
        if let monitor = clickMonitor {
            NSEvent.removeMonitor(monitor)
            clickMonitor = nil
        }
        // Click-through is immediate; order out once hidden so WindowServer
        // drops the compositor surface instead of letting it go stale while closed.
        p.ignoresMouseEvents = true
        if plan.orderOutImmediately {
            p.alphaValue = 0
            p.orderOut(nil)
            NotificationCenter.default.post(name: .crispPanelDidClose, object: nil)
            return
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = plan.fadeDuration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            p.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            // Hidden now: order out cleanly and collapse tool/nav sections unless
            // a newer open/close transition superseded this fade.
            MainActor.assumeIsolated {
                guard let self, self.panelLifecycle.shouldFinalizeClose(generation: plan.generation) else { return }
                p.orderOut(nil)
                NotificationCenter.default.post(name: .crispPanelDidClose, object: nil)
            }
        })
    }
}

// MARK: - Menu bar appearance

extension AppDelegate {
    private func wireStatusItemAppearance() {
        let settings = SettingsService.shared
        let monitor = SystemMonitorService.shared
        monitor.setMenuBarTempEnabled(settings.menuBarDisplayMode != .iconOnly)
        updateStatusItemAppearance(currentStatusRenderState(), forceRelayout: true)

        settings.$menuBarDisplayMode
            .dropFirst()
            .sink { mode in
                SystemMonitorService.shared.setMenuBarTempEnabled(mode != .iconOnly)
            }
            .store(in: &statusItemCancellables)

        let styleChanges = Publishers.MergeMany(
            settings.$menuBarDisplayMode.map { _ in () }.eraseToAnyPublisher(),
            settings.$menuBarTemperatureStyle.map { _ in () }.eraseToAnyPublisher(),
            settings.$menuBarThermalColor.map { _ in () }.eraseToAnyPublisher(),
            settings.$menuBarCustomSymbol.map { _ in () }.eraseToAnyPublisher(),
            settings.$temperatureUnit.map { _ in () }.eraseToAnyPublisher(),
            settings.$showTemperatureDecimal.map { _ in () }.eraseToAnyPublisher(),
            monitor.$cpuTemperatureC.map { _ in () }.eraseToAnyPublisher()
        )
        styleChanges
            .receive(on: RunLoop.main)
            .sink { [weak self] in
                guard let self else { return }
                self.updateStatusItemAppearance(self.currentStatusRenderState(), forceRelayout: false)
            }
            .store(in: &statusItemCancellables)
    }

    private func currentStatusRenderState() -> StatusItemRenderState {
        let settings = SettingsService.shared
        let celsius = SystemMonitorService.shared.cpuTemperatureC
        let zone: ThermalColorZone = settings.menuBarThermalColor
            ? ThermalColorZone.from(celsius: celsius)
            : .normal
        return StatusItemRenderState(
            mode: settings.menuBarDisplayMode,
            tempStyle: settings.menuBarTemperatureStyle,
            symbol: settings.menuBarCustomSymbol,
            unit: settings.temperatureUnit,
            showDecimal: settings.showTemperatureDecimal,
            thermalZone: zone,
            tempText: TemperatureFormatter.format(
                celsius: celsius,
                unit: settings.temperatureUnit,
                showDecimal: settings.showTemperatureDecimal
            )
        )
    }

    private func updateStatusItemAppearance(_ state: StatusItemRenderState, forceRelayout: Bool) {
        guard let item = statusItem, let button = item.button else { return }
        let normalized = StatusItemRenderState(
            mode: state.mode,
            tempStyle: state.mode == .cpuTemperature ? state.tempStyle : .compact,
            symbol: state.mode == .cpuTemperature ? "" : state.symbol,
            unit: state.unit,
            showDecimal: state.showDecimal,
            thermalZone: state.mode == .iconOnly ? .normal : state.thermalZone,
            tempText: state.mode == .iconOnly ? "" : state.tempText
        )
        guard forceRelayout || normalized != lastStatusRender else { return }
        lastStatusRender = normalized

        let layoutKey = StatusItemLayoutKey.from(normalized)
        let targetLength = layoutKey.reservedLength
        let modeChanged = forceRelayout || lastStatusLayoutKey?.mode != normalized.mode
        let lengthChanged = forceRelayout || lastStatusItemLength != targetLength
        let symbolChanged = forceRelayout || lastStatusLayoutKey?.symbol != normalized.symbol
        let styleChanged = forceRelayout || lastStatusLayoutKey?.tempStyle != normalized.tempStyle
        lastStatusLayoutKey = layoutKey

        // Fast path: temperature text/color/style changed without altering mode or reserved width.
        if !modeChanged, !lengthChanged, normalized.mode != .iconOnly, let metricView = statusBarMetricView {
            if symbolChanged || styleChanged {
                let showIcon = normalized.mode == .iconAndTemperature
                let symbolImage = showIcon ? statusBarSymbolImage(named: normalized.symbol) : nil
                metricView.configureLayout(style: normalized.tempStyle, showIcon: showIcon, image: symbolImage)
            }
            metricView.updateContent(text: normalized.tempText, thermalZone: normalized.thermalZone)
            button.setAccessibilityTitle("Crisper \(normalized.tempText)")
            return
        }

        applyStatusItemLayout(
            normalized,
            item: item,
            button: button,
            targetLength: targetLength,
            shouldResetHighlight: modeChanged || lengthChanged
        )
    }

    private func applyStatusItemLayout(
        _ normalized: StatusItemRenderState,
        item: NSStatusItem,
        button: NSStatusBarButton,
        targetLength: CGFloat,
        shouldResetHighlight: Bool
    ) {
        lastStatusItemLength = targetLength
        if shouldResetHighlight {
            StatusItemHighlight.resetLayoutState()
        }

        switch normalized.mode {
        case .cpuTemperature, .iconAndTemperature:
            let metricView = ensureStatusBarMetricView(on: button)
            let showIcon = normalized.mode == .iconAndTemperature
            let symbolImage = showIcon ? statusBarSymbolImage(named: normalized.symbol) : nil
            button.image = nil
            button.imagePosition = .noImage
            button.title = ""
            button.attributedTitle = NSAttributedString()
            metricView.isHidden = false
            metricView.configureLayout(style: normalized.tempStyle, showIcon: showIcon, image: symbolImage)
            metricView.updateContent(text: normalized.tempText, thermalZone: normalized.thermalZone)
            button.setAccessibilityTitle("Crisper \(normalized.tempText)")
            item.length = targetLength
        case .iconOnly:
            statusBarMetricView?.isHidden = true
            button.title = ""
            button.attributedTitle = NSAttributedString()
            button.image = statusBarSymbolImage(named: normalized.symbol)
            button.imagePosition = .imageOnly
            button.setAccessibilityTitle("Crisper")
            item.length = targetLength
            button.invalidateIntrinsicContentSize()
        }

        let baseLength: CGFloat? = targetLength > 0 ? targetLength : nil
        DispatchQueue.main.async { [weak item] in
            StatusItemHighlight.makeRoom(for: item?.button, baseLength: baseLength)
        }
    }

    private func ensureStatusBarMetricView(on button: NSStatusBarButton) -> StatusBarMetricView {
        if let existing = statusBarMetricView {
            if existing.superview !== button {
                button.addSubview(existing)
                pinMetricView(existing, to: button)
            }
            return existing
        }
        let view = StatusBarMetricView(frame: button.bounds)
        button.addSubview(view)
        pinMetricView(view, to: button)
        statusBarMetricView = view
        return view
    }

    private func pinMetricView(_ view: StatusBarMetricView, to button: NSStatusBarButton) {
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: button.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: button.trailingAnchor),
            view.topAnchor.constraint(equalTo: button.topAnchor),
            view.bottomAnchor.constraint(equalTo: button.bottomAnchor)
        ])
    }

    private func statusBarSymbolImage(named name: String) -> NSImage? {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: "Crisper")
            ?? NSImage(systemSymbolName: MenuBarSymbolCatalog.defaultSymbol, accessibilityDescription: "Crisper")
        image?.isTemplate = true
        return image
    }
}

// MARK: - Panel window

extension AppDelegate {
    /// One block of the expanded display detail: indented, on the shaded band.
    private func detailBlock<V: View>(_ id: String, isOpen: @escaping () -> Bool, live: Bool,
                                      @ViewBuilder _ content: () -> V) -> PanelBlock {
        let b = PanelBlock(id: id, host: hostPanelBlock(id) { content().padding(.leading, 4) }, isOpen: isOpen)
        b.banded = true
        b.liveInFlight = live
        return b
    }

    /// The flat Keep Awake row and its expandable mode picker. Built here to keep
    /// rebuildBlocksIfNeeded concise.
    private func keepAwakeBlocks() -> [PanelBlock] {
        guard !KeepAwakeService.isDisabledByPolicy else { return [] }
        let state = sectionState
        let row = PanelBlock(id: "keepawake", host: hostPanelBlock("keepawake") {
            KeepAwakeRow(state: state)
        }, isOpen: { true })
        row.liveInFlight = true   // chevron
        let list = PanelBlock(id: "keepawake-modes", host: hostPanelBlock("keepawake-modes") {
            KeepAwakeModesBlock(state: state).padding(.leading, 8)
        }, isOpen: { state.showKeepAwakeModes })
        return [row, list]
    }

    /// The Rotation row's head and list (#258). Built here, not in rebuildBlocksIfNeeded,
    /// which is at its length cap.
    private func rotationBlocks(_ display: DisplayInfo, detailOpen: @escaping () -> Bool) -> [PanelBlock] {
        let id = display.displayID, uuid = display.displayUUID, state = sectionState
        let controller = RotationController(display: display, displayManager: displayManager)
        let listOpen = { detailOpen() && state.rotationOpenIDs.contains(id) }
        return [
            detailBlock("drot-head-\(uuid)", isOpen: detailOpen, live: true) {
                RotationHeadBlock(controller: controller, state: state)
            },
            detailBlock("drot-body-\(uuid)", isOpen: listOpen, live: false) {
                RotationListBlock(controller: controller)
            }
        ]
    }

    private func hostPanelBlock<V: View>(_ id: String, @ViewBuilder _ content: () -> V) -> NSView {
        let h = CountedHostingView(rootView: AnyView(
            BlockHost(onHeight: { [weak self] h in self?.canvas.contentChanged(id, height: h) }) {
                content()
            }
            .environmentObject(displayManager)
        ))
        // Blocks near the window's edges otherwise get a phantom safe-area
        // inset, misplacing clicks. See docs/panel-resize.md (failure map #9).
        h.safeAreaRegions = []
        return h
    }

    private func makePanel() -> MenuPanel {
        let p = MenuPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        // Order matters: isFloatingPanel assigns the window level (.floating, 3),
        // so setting it after silently discards the level and the panel runs
        // below other apps' utility windows.
        p.isFloatingPanel = true
        p.level = .popUpMenu
        p.hidesOnDeactivate = false
        p.isMovable = false
        p.isOpaque = false
        p.backgroundColor = .clear
        // Shadow is a CALayer twin (PanelCanvas), not the WindowServer's. See
        // docs/panel-resize.md (Shadow twin).
        p.hasShadow = false
        p.animationBehavior = .none
        p.isReleasedWhenClosed = false
        // Must be able to join the Space of a full-screen app: from its revealed
        // menu bar the click registers (icon highlights) but the panel otherwise
        // lands invisibly on the desktop Space. Stationary, not transient: the
        // panel stays ordered in while closed, so a click on the wallpaper
        // (Show Desktop) swept it aside with the app windows and it opened
        // off screen (#186).
        p.collectionBehavior = [.stationary, .ignoresCycle, .canJoinAllSpaces, .fullScreenAuxiliary]
        p.delegate = self
        p.onCancel = { [weak self] in self?.closePanel() }
        return p
    }

    /// Closes an open panel (or flushes a mid-fade window) before display/system
    /// sleep so it never sits ordered-in through display teardown.
    private func handlePanelForSleep() {
        guard let p = panel else { return }
        switch panelLifecycle.handleSleep(windowVisible: p.isVisible) {
        case .closeImmediately:
            closePanel(animated: false)
        case .orderOutLingeringWindow:
            p.alphaValue = 0
            p.orderOut(nil)
        case .none, .renewOpenSurface:
            break
        }
    }

    /// Renews an open panel's WindowServer surface after a display hotplug /
    /// Smart Dummy teardown storm settles, or finishes hiding any lingering
    /// mid-fade window.
    private func handleScreenParametersChanged() {
        guard let p = panel else { return }
        repositionWorkItem?.cancel()
        repositionWorkItem = nil
        switch panelLifecycle.handleDisplayReconfiguration(windowVisible: p.isVisible) {
        case .renewOpenSurface:
            let work = DispatchWorkItem { [weak self] in
                guard let self, let panel = self.panel, self.isPanelShown else { return }
                self.renewOpenPanelSurface(panel, preferOrigin: true)
            }
            repositionWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
        case .orderOutLingeringWindow:
            p.alphaValue = 0
            p.orderOut(nil)
        case .none, .closeImmediately:
            break
        }
    }

    /// Reconciles the panel after system/display wake: renews an open panel's
    /// surface on the settled display or flushes any lingering hidden window.
    private func reconcilePanelSurfaceAfterWake() {
        guard let p = panel else { return }
        switch panelLifecycle.handleWake(windowVisible: p.isVisible) {
        case .renewOpenSurface:
            renewOpenPanelSurface(p, preferOrigin: true)
        case .orderOutLingeringWindow:
            p.alphaValue = 0
            p.orderOut(nil)
        case .none, .closeImmediately:
            break
        }
    }

    /// Cycles orderOut -> reposition -> orderFrontRegardless for a panel that
    /// stayed open across a display reconfiguration or wake so WindowServer
    /// re-attaches a fresh compositor surface to the live display.
    private func renewOpenPanelSurface(_ p: MenuPanel, preferOrigin: Bool) {
        guard isPanelShown else { return }
        isRenewingPanelSurface = true
        defer { isRenewingPanelSurface = false }
        p.orderOut(nil)
        positionPanel(p, preferOrigin: preferOrigin)
        rebuildBlocksIfNeeded()
        canvas.refreshAppearance()
        p.alphaValue = 1
        p.ignoresMouseEvents = false
        p.orderFrontRegardless()
        p.displayIfNeeded()
        canvas.retargetLinkIfNeeded(force: true)
        canvas.wakeSpring()
        p.makeKey()
        Self.log.notice("open panel surface renewed after display/wake reconfiguration")
    }

    private func scheduleSessionFallback(for generation: UInt64) {
        sessionFallbackWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.sessionFallbackWorkItem = nil
            guard self.panelLifecycle.shouldFallbackOpen(
                forSessionGeneration: generation,
                hasActiveSession: self.hasStatusItemSession
            ) else { return }
            Self.log.notice("expanded interface session did not begin; opening panel directly")
            self.showPanel()
        }
        sessionFallbackWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + PanelLifecycleState.sessionFallbackDelay, execute: work)
    }
}

// MARK: - NSWindowDelegate

extension AppDelegate {
    func windowDidResignKey(_ notification: Notification) {
        if (notification.object as? MenuPanel) === panel {
            if isRenewingPanelSurface { return }
            // Don't dismiss while our own admin auth dialog is up: it steals key
            // as it appears (the HiDPI override install prompt). Same for a
            // tracking menu or an in-panel confirmation alert, which take key.
            if PanelOpenGuard.suppressAutoDismiss || PanelOpenGuard.isMenuTracking
                || PanelOpenGuard.isConfirmationActive { return }
            // A soft-reconnect just settled: focus steals in its wake are system
            // noise, not the user clicking away (those still close via the global
            // click monitor, which ignores this grace).
            if Date() < PanelOpenGuard.resignKeyGraceUntil { return }
            // Takes key, but isn't a click-away: the press is on Crisp's own
            // status item, whose interceptor already owns the toggle. Closing
            // here too would let that toggle reopen the panel it just hid.
            if isPointerOverStatusItem { return }
            // Same crossfade caveat as the click monitor: the snapshot window can
            // steal key mid-click inside the panel. Test the visible shell
            // (window frame includes shadow margins).
            if canvas.visibleScreenFrame().contains(NSEvent.mouseLocation) { return }
            closePanel()
        }
    }
}

// MARK: - Expanded interface session (#236)

extension AppDelegate {
    /// True on macOS 27, where a left click on the item opens the panel through an
    /// expanded interface session. Built without the macOS 27 SDK, the item keeps
    /// the older click path.
    var usesStatusItemSession: Bool {
        #if compiler(>=6.4)
        if #available(macOS 27.0, *) { return statusItem?.expandedInterfaceDelegate != nil }
        #endif
        return false
    }

    var hasStatusItemSession: Bool {
        #if compiler(>=6.4)
        if #available(macOS 27.0, *) { return statusItem?.expandedInterfaceSession != nil }
        #endif
        return false
    }

    /// Asks the menu bar for the session a left click starts, so a right click gets
    /// the same system light. Private (`_requestExpandedInterfaceSession`, macOS 27);
    /// false when the item does not answer to it.
    func requestStatusItemSession() -> Bool {
        let selector = NSSelectorFromString("_requestExpandedInterfaceSession")
        guard let item = statusItem, item.responds(to: selector) else { return false }
        item.perform(selector)
        return true
    }

    /// The panel closed some other way (a click outside, Escape, a hotkey): the
    /// session must be told, or the system keeps the item lit and tracking.
    func endStatusItemSession() {
        #if compiler(>=6.4)
        if #available(macOS 27.0, *) { statusItem?.expandedInterfaceSession?.cancel() }
        #endif
    }
}

#if compiler(>=6.4)
/// macOS 27's own path for an item that shows a window instead of a menu: the
/// system lights the item and tracks it like a menu, so nothing has to sit over
/// the item to catch its clicks (that window took the clicks of the menu bar's
/// overflow control, #236). See docs/ui-notes.md (AppDelegate: expanded interface session).
@available(macOS 27.0, *)
extension AppDelegate: @MainActor NSStatusItemExpandedInterfaceDelegate {
    func statusItem(_ statusItem: NSStatusItem, didBegin session: NSStatusItemExpandedInterfaceSession) {
        sessionFallbackWorkItem?.cancel()
        sessionFallbackWorkItem = nil
        // Opened by a hotkey or a right click, the panel is up without a session;
        // a left click then closes it, as it always has. If `isPanelShown` ever
        // desynced from window visibility, recover cleanly and show.
        switch panelLifecycle.handleSessionDidBegin(windowVisible: panel?.isVisible ?? false) {
        case .close:
            closePanel()
        case .show:
            showPanel()
        }
    }

    func statusItemDidEndExpandedInterfaceSession(_ statusItem: NSStatusItem, animated: Bool) {
        closePanel()
    }
}
#endif
