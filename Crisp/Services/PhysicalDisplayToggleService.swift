import AppKit
import CoreGraphics
import ColorSync
import IOKit
import os

/// Disconnects / reconnects REAL (physical) displays via the private SkyLight API
/// `SLSConfigureDisplayEnabled`, the way BetterDisplay's "Disconnect Display" works.
/// Apple Silicon only (`isSupported`); on Intel the API doesn't perform a true disconnect.
/// A disabled display drops out of CGGetOnlineDisplayList/CGGetActiveDisplayList but still
/// enumerates via SLSGetDisplayList, so `disconnected` keeps its own snapshot for the UI.
/// See docs/display-notes.md (PhysicalDisplayToggleService).
@MainActor
final class PhysicalDisplayToggleService: ObservableObject {
    static let shared = PhysicalDisplayToggleService()
    private init() {
        loadReconnectSnapshot()
        loadParked()
        observeSleepAndWake()
    }

    var wakeObservers: [NSObjectProtocol] = []

    /// Set by DisplayManager at launch. The restore below needs a DisplayInfo to read and put
    /// back a display's HDR switch, and this service otherwise works from CGDirectDisplayIDs.
    weak var displayManager: DisplayManager?
    /// Disconnects and the user's reconnects run one at a time: two disconnects that both
    /// passed the last-screen guard while the DDC hold drained turned every screen off.
    private let connectionQueue = DisplayConnectionQueue()

    /// Snapshot of a display we disconnected, kept because a disconnected display no longer
    /// appears in DisplayManager.displays, so we need its metadata to render a Reconnect row.
    struct DisconnectedDisplay: Identifiable, Codable, Sendable, Equatable {
        let uuid: String            // stable identity across CGDirectDisplayID reassignment
        var displayID: CGDirectDisplayID  // last-known ID (used to reconnect)
        var name: String
        var width: Int
        var height: Int
        /// Whether this was the built-in panel, captured at disconnect time. Optional so
        /// records written before this field decode instead of throwing away the whole list.
        var isBuiltin: Bool?
        /// The input to switch the monitor back to on Reconnect, when it left through an
        /// input switch (InputSwitchService). Optional for the same reason as isBuiltin.
        var returnInput: UInt16?
        /// For the built-in: UUIDs of the externals lit when it was disconnected, so a parked
        /// record knows which dock to re-apply on (#202). Optional for the same reason as isBuiltin.
        var companions: [String]?
        var hardwareIdentity: DDCServiceMatcher.Identity?
        /// Keep offering Reconnect without switching the display off again if it comes back late.
        var reconnectRequested: Bool?
        var id: String { uuid }
    }

    enum ToggleError: Error, Sendable, CustomStringConvertible {
        case unsupportedPlatform
        case wouldLeaveNoActiveDisplay
        case configurationFailed(CGError)
        case displayNotFound
        case inputRestoreFailed
        case persistenceFailed
        /// The 10s wrapper only stops waiting; it can't cancel CGCompleteDisplayConfiguration,
        /// so this is not proof the change didn't take.
        case timedOut

        var description: String {
            switch self {
            case .unsupportedPlatform:
                return String(localized: "Physical display disconnect requires Apple Silicon (macOS 13+).")
            case .wouldLeaveNoActiveDisplay:
                return String(localized: "Refusing to disconnect: it would leave no active display.")
            case .configurationFailed(let err):
                return String(localized: "Display configuration failed (CGError \(String(err.rawValue))).")
            case .displayNotFound:
                return String(localized: "Display not found.")
            case .inputRestoreFailed:
                return String(localized: "Could not switch the display back to its Mac input. Try reconnecting again.")
            case .persistenceFailed:
                return String(localized: "Could not save display connection state. Try reconnecting again.")
            case .timedOut:
                return String(localized: "Display configuration timed out; result is unknown. Check display status before retrying.")
            }
        }
    }

    // MARK: - State

    /// Displays the user has disconnected and can reconnect. Persisted (by UUID) so wake and
    /// relaunch can restore the intended state.
    @Published var disconnected: [DisconnectedDisplay] = []
    /// Displays that are already back online in macOS, whose DDC switch back to the Mac input
    /// failed and remains retryable from the UI or `crisperctl display connect` (P1-6 / R2-5).
    @Published var pendingInputRestores: [PhysicalDisplayReconnectPolicy.PendingInputRestore] = []
    /// UUIDs whose DDC return-input write is actively in flight (R2-5).
    var inputRestoreInFlight: Set<String> = []
    /// Active input-restore tasks so concurrent `display connect` callers await completion
    /// rather than misreporting success while the DDC switch is still running (R2-5).
    var inputRestoreTasks: [String: Task<Bool, Never>] = [:]

    let persistenceStore = PhysicalDisplayReconnectPolicy.PersistenceStore()
    /// Dead-man markers for displays softReconnect is (or was, if the app died) mid-toggle on.
    /// A list: two displays can blink at once. See softReconnect / recoverStrandedSoftReconnect.
    private let softReconnectPendingKey = "crisp.PhysicalDisplayToggleService.softReconnectPending"
    /// Displays whose softReconnect is mid-blink right now, so recovery and the disabled-display
    /// sweep don't re-enable one out from under its own retry loop.
    var softReconnectInFlight: Set<String> = []
    /// UUIDs mid-reconnect right now. reconcile() must not read `disconnected` for these: a
    /// reconfig callback firing before setEnabled(true) returns would see the record still in
    /// place and switch the display straight back off.
    private var reconnectInFlight: Set<String> = []
    /// Thread-safe count of active disconnect / soft-reconnect disable WindowServer commits (R4-4 / R5-4).
    /// Decremented synchronously inside `CGHelpers.runWithTimeout`'s inner `defer` with zero MainActor hop.
    private nonisolated let activeDisconnectCounter = OSAllocatedUnfairLock(initialState: 0)
    var activeDisconnectTransactionCount: Int {
        activeDisconnectCounter.withLock { $0 }
    }
    /// Reversible pre-quit barrier preventing new physical disconnects / blinks during termination (R5-4).
    var isDisconnectingPausedForTermination: Bool = false

    /// UUIDs whose disable or enable timed out and may still land (#33 had WindowServer hold
    /// a commit for 29.5 s). reconcile() leaves them alone until enumeration settles it, so
    /// it does not send a second change into the pending one.
    var awaitingLateCommit: Set<String> = []

    private typealias PendingSoftReconnect = PhysicalDisplayReconnectPolicy.PendingSoftReconnect

    func pendingSoftReconnects() -> [PhysicalDisplayReconnectPolicy.PendingSoftReconnect] {
        PhysicalDisplayReconnectPolicy.decodePendingSoftReconnects(
            data: UserDefaults.standard.data(forKey: softReconnectPendingKey),
            legacyUUIDs: UserDefaults.standard.stringArray(forKey: softReconnectPendingKey)
        )
    }

    private func savePendingSoftReconnects(_ pending: [PendingSoftReconnect]) {
        if pending.isEmpty {
            UserDefaults.standard.removeObject(forKey: softReconnectPendingKey)
        } else if let data = try? JSONEncoder().encode(pending) {
            UserDefaults.standard.set(data, forKey: softReconnectPendingKey)
        }
    }

    private func addPendingSoftReconnect(_ displayUUID: String, displayID: CGDirectDisplayID) {
        var pending = pendingSoftReconnects().filter { $0.uuid != displayUUID }
        pending.append(PendingSoftReconnect(uuid: displayUUID, displayID: displayID))
        savePendingSoftReconnects(pending)
    }

    func removePendingSoftReconnect(_ displayUUID: String) {
        savePendingSoftReconnects(pendingSoftReconnects().filter { $0.uuid != displayUUID })
    }

    // MARK: - Logging

    /// Every step here logs: issue #33 (a whole-machine freeze on reconnect) had only
    /// WindowServer's side of the story. See docs/display-notes.md (PhysicalDisplayToggleService).
    nonisolated static let log = Logger(subsystem: "com.crisp.app", category: "display")

    /// Matches DDCService's threshold so slow operations read the same across categories.
    private nonisolated static let slowOpThresholdMs = 500.0

    private nonisolated static func millisSince(_ start: DispatchTime) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
    }

    // MARK: - Support gate

    /// True only on Apple Silicon. The disconnect API is a no-op / misbehaves on Intel.
    let isSupported: Bool = {
        #if arch(arm64)
        return true
        #else
        return false
        #endif
    }()

    // MARK: - Queries

    func isDisconnected(uuid: String) -> Bool {
        disconnected.contains { $0.uuid == uuid }
    }

    func hasPendingInputRestore(uuid: String) -> Bool {
        pendingInputRestores.contains { $0.uuid == uuid }
    }

    func hasIncompleteInputRestore(uuid: String) -> Bool {
        PhysicalDisplayReconnectPolicy.hasIncompleteInputRestore(
            uuid: uuid,
            pendingInputRestores: pendingInputRestores,
            inFlightInputRestores: inputRestoreInFlight
        )
    }

    func clearPendingInputRestore(uuid: String) {
        guard hasPendingInputRestore(uuid: uuid) else { return }
        var nextPending = pendingInputRestores
        PhysicalDisplayReconnectPolicy.clearPendingInputRestore(uuid: uuid, in: &nextPending)
        pendingInputRestores = nextPending
        savePendingInputRestores(nextPending)
    }

    nonisolated static let headlessFallbackVendor: UInt32 = 0x756E_6B6E  // 'unkn'
    nonisolated static let headlessFallbackModel: UInt32 = 0x7669_7274   // 'virt'

    /// Online physical display IDs (including hardware-mirrored targets), excluding Crisper virtual
    /// displays, soft-disconnected records, macOS `'unkn'/'virt'` fallback, and `0/0` stubs.
    private func onlinePhysicalDisplayIDs() -> Set<CGDirectDisplayID> {
        let virtual = VirtualDisplayService.shared
        let softDisconnectedUUIDs = Set(disconnected.map(\.uuid))
        var result: Set<CGDirectDisplayID> = []
        for id in onlineDisplayIDs() {
            if virtual.isVirtualDisplay(id) { continue }
            if !softDisconnectedUUIDs.isEmpty, softDisconnectedUUIDs.contains(uuid(for: id)) {
                continue
            }
            if CGDisplayIsBuiltin(id) == 0 {
                let vendor = CGDisplayVendorNumber(id)
                let model = CGDisplayModelNumber(id)
                if vendor == Self.headlessFallbackVendor && model == Self.headlessFallbackModel { continue }
                if vendor == 0 && model == 0 { continue }
            }
            result.insert(id)
        }
        return result
    }

    /// Online physical displays (including hardware-mirrored targets), excluding Crisper virtual
    /// displays, soft-disconnected records, macOS `'unkn'/'virt'` fallback, and `0/0` stubs.
    func onlinePhysicalDisplayCount() -> Int {
        onlinePhysicalDisplayIDs().count
    }

    /// True if disconnecting `display` now would leave no *viewable* screen. Uses online physical
    /// display count so hardware-mirrored pairs are not misread as a single screen, and allows
    /// disconnecting the true last physical display only when Smart Dummy is mounted or enabled on AC.
    func wouldLeaveNoActiveDisplay(_ displayID: CGDirectDisplayID) -> Bool {
        guard CGDisplayIsOnline(displayID) != 0 && onlinePhysicalDisplayCount() <= 1 else {
            return false
        }
        let smartDummy = VirtualDisplayService.shared
        if smartDummy.isSmartDummyMounted {
            return false
        }
        if smartDummy.isSmartDummyEnabled && smartDummy.liveInput.isOnACPower {
            return false
        }
        return true
    }

    /// All display IDs known to the window server, INCLUDING ones disabled via
    /// `SLSConfigureDisplayEnabled` (which `CGGetOnlineDisplayList` omits).
    private func allDisplaysIncludingDisabled() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard SLSGetDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard SLSGetDisplayList(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    /// Active physical (non-virtual) screens. Used by the Disconnect row and the launch
    /// re-apply; the blackout rescue uses phantomAwareActiveDisplayCount instead.
    private func physicalActiveDisplayCount() -> Int {
        viewableActiveDisplays().count
    }

    private func viewableActiveDisplays() -> [CGDirectDisplayID] {
        ScreenCount.viewable(activeEntries()).map(\.id)
    }

    private func activeEntries() -> [ScreenCount.Entry] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        let virtual = VirtualDisplayService.shared
        return ids.prefix(Int(count)).map { id in
            ScreenCount.Entry(id: id, isCrispVirtual: virtual.isVirtualDisplay(id), isBuiltin: CGDisplayIsBuiltin(id) == 1,
                              vendor: CGDisplayVendorNumber(id), model: CGDisplayModelNumber(id))
        }
    }

    /// physicalActiveDisplayCount with the #112 phantoms (stale post-wake externals) filtered
    /// by port presence. Read only by restoreIfNoActiveDisplay: a wrong answer here can only
    /// make the rescue fire, never hide a row or refuse a remembered disconnect.
    /// See docs/display-notes.md (phantomAwareActiveDisplayCount).
    private func phantomAwareActiveDisplayCount() -> Int {
        ScreenCount.phantomAwareCount(activeEntries(), portCap: liveDisplayPortCount(), hasProductName: Self.hasProductName)
    }

    /// Whether CoreDisplay still knows the display by name; empty for a #112 phantom or a
    /// display WindowServer is mid-re-enumerating. See docs/display-notes.md
    /// (phantomAwareActiveDisplayCount).
    private static func hasProductName(_ id: CGDirectDisplayID) -> Bool {
        guard let info = _CoreDisplayCreateInfoDictionary?(id)?.takeRetainedValue() as? [String: Any] else {
            return false
        }
        if let names = info["DisplayProductName"] as? [String: Any] {
            return names.values.contains { ($0 as? String)?.isEmpty == false }
        }
        return (info["DisplayProductName"] as? String)?.isEmpty == false
    }

    /// Reads the port transport nodes; ScreenCount.portCap decides what they say.
    /// See docs/display-notes.md (liveDisplayPortCount).
    private func liveDisplayPortCount() -> Int? {
        var nodes: [ScreenCount.PortNode] = []
        for cls in ["IOPortTransportStateDisplayPort", "IOPortTransportStateCIO", "IOPortTransportStateCC"] {
            var it: io_iterator_t = 0
            guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(cls), &it) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(it) }
            while case let node = IOIteratorNext(it), node != 0 {
                defer { IOObjectRelease(node) }
                let hpd = IORegistryEntryCreateCFProperty(node, "HPD_StateDescription" as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? String
                let sinks = IORegistryEntryCreateCFProperty(node, "SinkCount" as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? Int ?? 0
                nodes.append(ScreenCount.PortNode(hpd: hpd, sinkCount: sinks))
            }
        }
        return ScreenCount.portCap(nodes)
    }

    private func cgUUID(for displayID: CGDirectDisplayID) -> String? {
        guard let cf = CGDisplayCreateUUIDFromDisplayID(displayID),
              let s = CFUUIDCreateString(nil, cf.takeRetainedValue()) else { return nil }
        return s as String
    }

    func enumeratedDisplays() -> [PhysicalDisplayReconnectPolicy.EnumeratedDisplay] {
        allDisplaysIncludingDisabled().map { id in
            let hw = PhysicalDisplayReconnectPolicy.sanitizedHardwareIdentity(
                vendor: CGDisplayVendorNumber(id), product: CGDisplayModelNumber(id), serial: CGDisplaySerialNumber(id)
            )
            return .init(id: id, cgUUID: cgUUID(for: id), hardwareIdentity: hw)
        }
    }

    private func uuid(for displayID: CGDirectDisplayID) -> String {
        cgUUID(for: displayID) ?? "id-\(displayID)"
    }

    // MARK: - Disconnect / Reconnect

    /// Disconnects a physical display and records a snapshot for later reconnect. Refuses if it
    /// would leave zero active displays, so the user can never black out their only screen.
    /// Runs in `connectionQueue`, so the last-screen guard sees every earlier change.
    /// `fromPreset` (#211): a built-in disconnect leaves no parked record, so it ends at the next
    /// undock, and the restore of the other displays is awaited, so the preset's own settings
    /// land after it instead of being undone by it.
    @discardableResult
    func disconnect(_ display: DisplayInfo, returnInput: UInt16? = nil, fromPreset: Bool = false) async -> Result<Void, ToggleError> {
        await connectionQueue.run { await self.performDisconnect(display, returnInput: returnInput, fromPreset: fromPreset) }
    }

    private func performDisconnect(_ display: DisplayInfo, returnInput: UInt16?, fromPreset: Bool) async -> Result<Void, ToggleError> {
        guard !isDisconnectingPausedForTermination else { return .failure(.timedOut) }
        guard !softReconnectInFlight.contains(display.displayUUID) else { return .failure(.timedOut) }
        guard isSupported else { return .failure(.unsupportedPlatform) }
        // P1-5: Never fall back to a stale display.displayID if the UUID is no longer online.
        guard let displayID = onlineDisplayIDs().first(where: { uuid(for: $0) == display.displayUUID }) else {
            Self.log.notice("disconnect refused: \(display.displayUUID, privacy: .public) is no longer online")
            return .failure(.displayNotFound)
        }
        if wouldLeaveNoActiveDisplay(displayID) {
            Self.log.notice("disconnect refused: \(display.displayUUID, privacy: .public) id \(displayID, privacy: .public) is the last active display")
            return .failure(.wouldLeaveNoActiveDisplay)
        }
        var unownedSmartDummyHold = false
        if CGDisplayIsOnline(displayID) != 0 && onlinePhysicalDisplayCount() <= 1 {
            // Always acquire the disconnect hold (even if Smart Dummy is already mounted) so it
            // cannot self-yield while DDC hold or WindowServer commit is in progress (R2-4 / R3-4).
            let preMounted = await VirtualDisplayService.shared.mountBeforeLastPhysicalDisconnect()
            if !preMounted {
                Self.log.notice("disconnect refused: Smart Dummy failed to pre-mount before disconnecting last display \(displayID, privacy: .public)")
                return .failure(.wouldLeaveNoActiveDisplay)
            }
            unownedSmartDummyHold = true
        }
        defer {
            if unownedSmartDummyHold {
                VirtualDisplayService.shared.releaseLastPhysicalDisconnectHold()
            }
        }

        // A new click adds this dock's externals to the ones a parked record already knew.
        var companions: [String]?
        if display.isBuiltin, !fromPreset {
            let externals = viewableActiveDisplays().filter { $0 != displayID }.map { uuid(for: $0) }
            let known = parked?.uuid == display.displayUUID ? parked?.companions ?? [] : []
            companions = Array(Set(externals + known))
        }
        // Snapshot BEFORE disabling, afterwards the display is gone from the normal APIs.
        let snapshot = DisconnectedDisplay(
            uuid: display.displayUUID,
            displayID: displayID,
            name: display.name,
            width: display.pixelWidth,
            height: display.pixelHeight,
            isBuiltin: display.isBuiltin,
            returnInput: returnInput,
            companions: companions,
            hardwareIdentity: display.isBuiltin ? nil : DDCServiceMatcher.Identity(
                vendor: CGDisplayVendorNumber(displayID),
                product: CGDisplayModelNumber(displayID),
                serial: CGDisplaySerialNumber(displayID),
                location: DDCService.shared.channelLocation(for: displayID)
            )
        )

        Self.log.notice("disconnect requested: \(display.displayUUID, privacy: .public) id \(displayID, privacy: .public)")
        let otherStates = currentStates(excluding: [displayID])
        let preCommitCheck = makeDisconnectPreCommitCheck(uuid: display.displayUUID, expectedDisplayID: displayID)
        // R3-4 / R4-4: Track in-flight disconnect commit AND Smart Dummy hold inside `setEnabled`'s
        // inner WindowServer defer so even a 10s timeout keeps both active until the commit settles.
        let releaseHold = unownedSmartDummyHold
        unownedSmartDummyHold = false
        let counter = activeDisconnectCounter
        counter.withLock { $0 += 1 }
        let onTransactionFinished: @Sendable () -> Void = { @Sendable in
            counter.withLock { $0 = max(0, $0 - 1) }
            if releaseHold {
                _ = Task { @MainActor in VirtualDisplayService.shared.releaseLastPhysicalDisconnectHold() }
            }
        }
        let result = await setEnabled(
            false,
            displayID: displayID,
            preCommitCheck: preCommitCheck,
            onTransactionFinished: onTransactionFinished
        )
        switch result {
        case .success:
            clearPendingInputRestore(uuid: snapshot.uuid)
            remember(snapshot)
            PresetService.shared.noteConnectionChange()
            VirtualDisplayService.shared.evaluateNow(reason: "PhysicalDisplayDisconnected")
            if fromPreset {
                await restoreStates(otherStates)
            } else {
                Task { [weak self] in await self?.restoreStates(otherStates) }
            }
        case .failure(.timedOut):
            // Not proof the change failed (see ToggleError.timedOut). Without the record, a
            // disable that lands late has no Reconnect row and no blackout rescue.
            clearPendingInputRestore(uuid: snapshot.uuid)
            remember(snapshot)
            watchLateDisconnect(snapshot.uuid, displayID: displayID, otherStates: otherStates)
        default:
            break
        }
        return result
    }

    /// What an arrangement decides for one display: its mode, its rotation, and whether it is
    /// in HDR. `hdr` is nil for a display that has no HDR switch to put back.
    struct DisplayState {
        let id: CGDirectDisplayID
        let mode: CGDisplayMode
        let isVariableRefresh: Bool?
        let rotation: Double
        let hdr: Bool?
    }

    private func currentStates(excluding displayIDs: Set<CGDirectDisplayID> = []) -> [DisplayState] {
        let virtual = VirtualDisplayService.shared
        return onlineDisplayIDs()
            .filter { !displayIDs.contains($0) && !virtual.isVirtualDisplay($0) }
            .compactMap { id in
                CGDisplayCopyDisplayMode(id).map { mode in
                    DisplayState(
                        id: id, mode: mode,
                        isVariableRefresh: currentIsVariableRefresh(for: id, modeID: mode.ioDisplayModeID),
                        rotation: CGDisplayRotation(id), hdr: liveHDR(id)
                    )
                }
            }
    }

    private func currentIsVariableRefresh(for displayID: CGDirectDisplayID, modeID: Int32) -> Bool? {
        if let cached = displayManager?.displays.first(where: { $0.displayID == displayID })?.currentDisplayMode,
           cached.id == modeID {
            return cached.isVariableRefresh
        }
        return DisplayMode.currentMode(for: displayID)?.isVariableRefresh
    }

    private func liveHDR(_ displayID: CGDirectDisplayID) -> Bool? {
        guard let display = displayManager?.displays.first(where: { $0.displayID == displayID }),
              BrightnessBoostService.shared.isEligibleForHDRToggle(display) else { return nil }
        return BrightnessBoostService.shared.isHDREnabled(for: display)
    }

    /// The same mode in the menu's list, hidden HiDPI variants included.
    static func same(_ mode: CGDisplayMode, isVariableRefresh: Bool? = nil) -> (DisplayMode) -> Bool {
        {
            $0.width == mode.width && $0.height == mode.height && $0.pixelWidth == mode.pixelWidth
                && $0.pixelHeight == mode.pixelHeight && abs($0.refreshRate - mode.refreshRate) < 1
                && (isVariableRefresh == nil || $0.isVariableRefresh == isVariableRefresh)
        }
    }

    func restoreStates(_ states: [DisplayState]) async {
        // A mirror target's mode is driven by its source (see ResolutionService).
        let moved = {
            states.filter { state in
                guard self.onlineDisplayIDs().contains(state.id),
                      !MirroredModeService.shared.isActive(for: state.id) else { return false }
                if let current = CGDisplayCopyDisplayMode(state.id),
                   current.ioDisplayModeID != state.mode.ioDisplayModeID { return true }
                if CGDisplayRotation(state.id) != state.rotation { return true }
                if let hdr = state.hdr, self.liveHDR(state.id) != hdr { return true }
                return false
            }
        }
        // Poll for the re-arrangement (lands ~1s after commit) instead of a fixed sleep, so
        // the user-visible flip stays short.
        var changed = moved()
        for _ in 0..<30 where changed.isEmpty {
            try? await Task.sleep(nanoseconds: 100_000_000)
            changed = moved()
        }
        guard !changed.isEmpty else { return }
        try? await Task.sleep(nanoseconds: 100_000_000)
        for state in moved() {
            let id = state.id
            if let current = CGDisplayCopyDisplayMode(id),
               current.ioDisplayModeID != state.mode.ioDisplayModeID {
                let restored: Bool
                if let vrr = state.isVariableRefresh,
                   let exact = await ResolutionService.shared.reapply(on: id, where: Self.same(state.mode, isVariableRefresh: vrr)) {
                    restored = exact
                } else {
                    restored = await ResolutionService.shared.reapply(on: id, where: Self.same(state.mode)) ?? false
                }
                Self.log.notice("display \(id, privacy: .public) moved to \(current.width, privacy: .public)x\(current.height, privacy: .public) after the disconnect, restoring \(state.mode.width, privacy: .public)x\(state.mode.height, privacy: .public) @\(Int(state.mode.refreshRate), privacy: .public): \(restored ? "ok" : "failed", privacy: .public)")
            }
            let rotation = CGDisplayRotation(id)
            if rotation != state.rotation {
                let err = SLSSetDisplayRotation(id, Int32(state.rotation))
                Self.log.notice("display \(id, privacy: .public) turned to \(Int(rotation), privacy: .public) degrees after the disconnect, restoring \(Int(state.rotation), privacy: .public): \(err == .success ? "ok" : "failed", privacy: .public)")
            }
            if let hdr = state.hdr, liveHDR(id) != hdr,
               let display = displayManager?.displays.first(where: { $0.displayID == id }) {
                let restored = await BrightnessBoostService.shared.setHDRPreference(hdr, for: display)
                Self.log.notice("display \(id, privacy: .public) switched \(hdr ? "out of" : "into", privacy: .public) HDR after the disconnect, restoring: \(restored ? "ok" : "failed", privacy: .public)")
            }
        }
    }

    /// Reconnects a previously disconnected display and drops it from the disconnected set.
    /// `byUser` is false only for the blackout rescue; a user's Reconnect of the built-in holds
    /// the Tools switch off until the next undock.
    /// The blackout rescue (`byUser` false) skips `connectionQueue`: with no screen lit, it
    /// must not wait behind a change stuck in the DDC hold.
    @discardableResult
    func reconnect(uuid: String, byUser: Bool = true) async -> Result<Void, ToggleError> {
        guard byUser else { return await performReconnect(uuid: uuid, byUser: false) }
        return await connectionQueue.run { await self.performReconnect(uuid: uuid, byUser: true) }
    }

    private func performReconnect(uuid: String, byUser: Bool) async -> Result<Void, ToggleError> {
        guard isSupported else { return .failure(.unsupportedPlatform) }
        guard let index = disconnected.firstIndex(where: { $0.uuid == uuid }) else {
            // P1-6 / R2-5: Display is already online in macOS, but its DDC returnInput restore is
            // either actively in flight or persisted as pending — never misreport success!
            if byUser {
                if let inFlight = inputRestoreTasks[uuid] {
                    let restored = await inFlight.value
                    return restored ? .success(()) : .failure(.inputRestoreFailed)
                }
                if let pending = pendingInputRestores.first(where: { $0.uuid == uuid }) {
                    return await retryPendingInputRestoreLocked(pending)
                }
            }
            return .failure(.displayNotFound)
        }
        guard !awaitingLateCommit.contains(uuid), !reapplyInFlight.contains(uuid),
              reconnectInFlight.insert(uuid).inserted else { return .failure(.timedOut) }
        defer { reconnectInFlight.remove(uuid) }
        let record = disconnected[index]
        if onlineID(for: uuid) == nil {
            let candidates = reconnectTargets(for: record, rescuingBlackout: !byUser)
            guard !candidates.isEmpty else { return .failure(.displayNotFound) }
            let prevRequested = setReconnectRequestedIfNeeded(uuid: uuid, byUser: byUser)
            let outcome = await PhysicalDisplayReconnectPolicy.enableFirstReachable(
                candidates: candidates,
                attempt: { id in
                    Self.log.notice("reconnect requested: \(uuid, privacy: .public) id \(id, privacy: .public)")
                    return await self.setEnabled(true, displayID: id)
                },
                shouldFallback: { if case .configurationFailed = $0 { return true }; return false }
            )
            let result = outcome?.result ?? .failure(.displayNotFound)
            switch result {
            case .failure(.timedOut):
                watchLateReconnect(uuid, byUser: byUser); return .failure(.timedOut)
            case .failure:
                restoreReconnectRequested(uuid: uuid, previous: prevRequested); return result
            case .success:
                guard await verifyBackOnline(uuid: uuid, timeout: 2.0) else {
                    watchLateReconnect(uuid, byUser: byUser); return .failure(.timedOut)
                }
            }
        }
        if byUser, record.isBuiltin == true, SettingsService.shared.disconnectBuiltinWhenDocked {
            standDownUntilUndock = true
        }
        // R2-5 / R6-3: Atomically persist state transition BEFORE dropping `disconnected`.
        return await finalizeReconnectedRecord(record, byUser: byUser)
    }

    private func retryPendingInputRestoreLocked(
        _ pending: PhysicalDisplayReconnectPolicy.PendingInputRestore
    ) async -> Result<Void, ToggleError> {
        guard !awaitingLateCommit.contains(pending.uuid),
              reconnectInFlight.insert(pending.uuid).inserted else { return .failure(.timedOut) }
        defer { reconnectInFlight.remove(pending.uuid) }
        guard onlineID(for: pending.uuid) != nil else { return .failure(.displayNotFound) }
        let restored = await runTrackedInputRestore(
            uuid: pending.uuid,
            name: pending.name,
            returnInput: pending.returnInput
        )
        return restored ? .success(()) : .failure(.inputRestoreFailed)
    }

    private func setReconnectRequestedIfNeeded(uuid: String, byUser: Bool) -> Bool?? {
        guard byUser, let idx = disconnected.firstIndex(where: { $0.uuid == uuid }),
              disconnected[idx].reconnectRequested != true else { return nil }
        let previous = disconnected[idx].reconnectRequested
        disconnected[idx].reconnectRequested = true
        saveDesired()
        return .some(previous)
    }

    private func restoreReconnectRequested(uuid: String, previous: Bool??) {
        guard let previous, let idx = disconnected.firstIndex(where: { $0.uuid == uuid }) else { return }
        disconnected[idx].reconnectRequested = previous
        saveDesired()
    }

    /// R6-3: Atomically persists removal from `disconnected` BEFORE updating memory or reporting success.
    @discardableResult
    func completeReconnect(_ uuid: String) -> Bool {
        let updated = PhysicalDisplayReconnectPolicy.applyPlainReconnectCompletion(
            uuid: uuid,
            currentPending: pendingInputRestores,
            currentDisconnected: disconnected,
            recordUUID: \.uuid,
            persistTransition: { pendingSnapshot, disconnectedSnapshot in
                persistenceStore.persistReconnectTransition(
                    pending: pendingSnapshot,
                    disconnected: disconnectedSnapshot
                )
            }
        )
        guard updated.saved else {
            Self.log.error("Failed to persist reconnect removal for \(uuid, privacy: .public); preserving disconnected record")
            return false
        }
        disconnected = updated.disconnected
        PresetService.shared.noteConnectionChange()
        VirtualDisplayService.shared.evaluateNow(reason: "PhysicalDisplayReconnected")
        return true
    }

    /// Prefers the flag captured at disconnect time: in the all-black state, SLSGetDisplayList
    /// has collapsed to a placeholder and CGDisplayIsBuiltin answers garbage for stale IDs.
    func wasBuiltin(_ record: DisconnectedDisplay, id: CGDirectDisplayID) -> Bool {
        record.isBuiltin ?? (CGDisplayIsBuiltin(id) == 1)
    }

    func resolveCurrentID(for record: DisconnectedDisplay) -> CGDirectDisplayID? {
        allDisplaysIncludingDisabled().first { cgUUID(for: $0) == record.uuid }
    }

    func reconnectTargets(for record: DisconnectedDisplay, rescuingBlackout: Bool) -> [CGDirectDisplayID] {
        let others = Set(disconnected.lazy.filter { $0.uuid != record.uuid && $0.displayID != kCGNullDirectDisplay }.map(\.displayID))
        return PhysicalDisplayReconnectPolicy.resolveTargetCandidates(
            record: .init(displayID: record.displayID, uuid: record.uuid, hardwareIdentity: record.hardwareIdentity),
            enumerated: enumeratedDisplays(), onlineIDs: onlineDisplayIDs(), otherDisconnectedIDs: others,
            rescuingBlackout: rescuingBlackout, screensAsleep: screensAsleep,
            activeDisplayCount: rescuingBlackout ? phantomAwareActiveDisplayCount() : 0
        )
    }

    /// Safety net for softReconnect's re-enable retries all failing: sweeps every SLS-disabled
    /// display Crisp didn't disconnect on purpose, so a transient failure can't leave a screen
    /// stuck black. Leaves other apps' intentional disables alone.
    func reenableUnintentionallyDisabled(includingBlink: String? = nil) async {
        let onlineSet = onlineDisplayIDs()
        let intentionalUUIDs = Set(disconnected.map { $0.uuid })
        for id in allDisplaysIncludingDisabled() where !onlineSet.contains(id) {
            let displayUUID = uuid(for: id)
            guard !intentionalUUIDs.contains(displayUUID) else { continue }
            // A display mid-blink is off on purpose; racing it here would fight its own retry loop.
            guard !softReconnectInFlight.contains(displayUUID) || displayUUID == includingBlink else { continue }
            _ = await setEnabled(true, displayID: id)
        }
    }

    /// Display IDs currently online. SLS-disabled displays are omitted here (see
    /// allDisplaysIncludingDisabled), so "online" doubles as the enabled check.
    func onlineDisplayIDs() -> Set<CGDirectDisplayID> {
        var count: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetOnlineDisplayList(count, &ids, &count)
        return Set(ids.prefix(Int(count)))
    }

    /// True once the display is back in the online list. A successful setEnabled transaction
    /// is NOT proof: around sleep transitions it reports success while still disabled
    /// (verified live). Only enumeration counts.
    func verifyBackOnline(uuid displayUUID: String, timeout: TimeInterval = 1.0) async -> Bool {
        for _ in 0..<max(Int(timeout * 10), 1) {
            if onlineID(for: displayUUID) != nil { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return onlineID(for: displayUUID) != nil
    }

    func onlineID(for displayUUID: String) -> CGDirectDisplayID? {
        onlineDisplayIDs().first { uuid(for: $0) == displayUUID }
    }

    /// The disable half of verifyBackOnline, untrustworthy the same way: the transaction
    /// reports what was asked, not what took.
    func verifyOffline(displayID: CGDirectDisplayID, timeout: TimeInterval) async -> Bool {
        for _ in 0..<max(Int(timeout * 10), 1) {
            if !onlineDisplayIDs().contains(displayID) { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return false
    }

    /// Battery presence is the lid-independent laptop test for Clamshell Sleep: the built-in
    /// panel can vanish from the display list entirely while the lid is closed.
    static let hasBattery: Bool = {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return false }
        IOObjectRelease(service)
        return true
    }()

    /// Throwaway virtual display held while blinking a portable's sole active display, to
    /// block Clamshell Sleep (see docs/display-notes.md, softReconnect).
    private func makeBlinkSleepGuard() async -> CGVirtualDisplay? {
        let w = 1920, h = 1080, ppi = 110.0
        let descriptor = CGVirtualDisplayDescriptor()
        descriptor.sizeInMillimeters = CGSize(width: Double(w) / ppi * 25.4, height: Double(h) / ppi * 25.4)
        descriptor.maxPixelsWide = UInt32(w)
        descriptor.maxPixelsHigh = UInt32(h)
        descriptor.name = "Crisp Blink Guard"
        descriptor.vendorID = VirtualDisplayService.crispVirtualVendorID
        descriptor.productID = 0xB11C
        descriptor.serialNum = 0xB11C
        guard let vd = CGVirtualDisplay(descriptor: descriptor) else { return nil }
        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = false
        let mode: CGVirtualDisplayMode = CGVirtualDisplayMode(width: UInt(w), height: UInt(h), refreshRate: 60.0)
        settings.modes = [mode]
        let applied: Bool = await CGHelpers.runWithTimeout(seconds: 10, fallback: false) { vd.apply(settings) }
        guard applied, vd.displayID != kCGNullDirectDisplay else { return nil }
        for _ in 0..<20 {
            if onlineDisplayIDs().contains(vd.displayID) { return vd }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return nil
    }

    /// Displays whose remembered disconnect is mid-reapply, so a reconfiguration burst can't
    /// stack a second attempt on the same display.
    private var reapplyInFlight: Set<String> = []

    /// The other displays' modes as of the last refresh with no remembered display online:
    /// the arrangement WindowServer puts back once the remembered display goes off again.
    /// Must be captured before the reapply, not live inside it (measured, not reasoned: #101).
    /// See docs/display-notes.md (restoreStates).
    private var baselineModes: [DisplayState] = []

    /// One restore snapshot per reconcile pass, not one per record (two records each taking
    /// their own landed the same restore twice, 19ms apart).
    private var pendingPassModes: [DisplayState]?

    private var strandedRecoveryInFlight = false
    private var strandedRecoveryPending = false
    private var lingeringSleepGuard: CGVirtualDisplay?
    private static let settleRepolls = 10
    private static let settleRepollInterval: UInt64 = 100_000_000
    static let wakeSettleRepolls = 40
    static let wakeSettleSpan = 15.0
    var lastWake: DispatchTime?
    var screensAsleep = false
    private var restoreInFlight = false
    private var parked: DisconnectedDisplay?
    private let parkedKey = "crisp.PhysicalParkedDisconnect"
    private var parkedReapplyInFlight = false
    var standDownUntilUndock = false
}

// MARK: - Reconcile / Wake restore

extension PhysicalDisplayToggleService {
    /// Re-applies a remembered disconnect once its display is back online (reboot, replug, or
    /// macOS re-enabling it) so it doesn't have to be redone by hand every boot (issue #93);
    /// drops the record if it can't take, so the list never claims a lit display is
    /// disconnected. See docs/display-notes.md (reconcile).
    func reconcile() {
        guard !disconnected.isEmpty else { return }
        let onlineIDs = onlineDisplayIDs()
        let onlineUUIDs = Set(onlineIDs.map { uuid(for: $0) })
        let resurfaced = disconnected.filter { onlineUUIDs.contains($0.uuid) }
        guard !resurfaced.isEmpty else {
            // Baseline for restoreStates: a resolution picked in between is what goes back, not a stale one.
            baselineModes = currentStates()
            return
        }
        // Intel has no working disconnect to re-apply; forget the record and keep the UI honest.
        guard isSupported else {
            disconnected.removeAll { onlineUUIDs.contains($0.uuid) }
            saveDesired()
            return
        }
        for record in resurfaced where record.reconnectRequested == true
            && !reconnectInFlight.contains(record.uuid)
            && !awaitingLateCommit.contains(record.uuid) {
            if let returnInput = record.returnInput {
                // R2-5 / R5-5: Persist pendingInputRestores atomically BEFORE dropping `disconnected`.
                if beginInputRestoreBeforeDrop(uuid: record.uuid, name: record.name, returnInput: returnInput) {
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        _ = await self.runTrackedInputRestore(
                            uuid: record.uuid,
                            name: record.name,
                            returnInput: returnInput
                        )
                    }
                }
            } else {
                completeReconnect(record.uuid)
            }
        }
        let pending = resurfaced.filter {
            $0.reconnectRequested != true
                && !reapplyInFlight.contains($0.uuid)
                && !softReconnectInFlight.contains($0.uuid)
                && !reconnectInFlight.contains($0.uuid)
                && !awaitingLateCommit.contains($0.uuid)
        }
        guard !pending.isEmpty else { return }
        let leaving = Set(onlineIDs.filter { id in
            let displayUUID = uuid(for: id)
            return pending.contains { $0.uuid == displayUUID }
        })
        pendingPassModes = (baselineModes.isEmpty ? currentStates() : baselineModes)
            .filter { !leaving.contains($0.id) }
        for record in pending {
            reapplyInFlight.insert(record.uuid)
            Task { [weak self] in
                guard let self else { return }
                await self.reapplyRemembered(record.uuid)
                self.reapplyInFlight.remove(record.uuid)
            }
        }
    }

    /// Starts this pass's one restore, once a disable has actually moved things (restoreStates'
    /// window is finite).
    private func startPassRestoreIfNeeded() {
        guard let states = pendingPassModes else { return }
        pendingPassModes = nil
        Task { [weak self] in await self?.restoreStates(states) }
    }

    private func preMountSmartDummyIfNeeded(for liveID: CGDirectDisplayID, refused: inout Bool) async -> Bool {
        guard !refused, CGDisplayIsOnline(liveID) != 0, onlinePhysicalDisplayCount() <= 1 else {
            return false
        }
        // Always hold Smart Dummy through commit (even if already mounted) so it cannot self-yield (R2-4).
        if await VirtualDisplayService.shared.mountBeforeLastPhysicalDisconnect() {
            return true
        }
        refused = true
        return false
    }

    private func reapplyRemembered(_ recordUUID: String) async {
        guard !isDisconnectingPausedForTermination, !reconnectInFlight.contains(recordUUID) else { return }
        guard let liveID = onlineDisplayIDs().first(where: { uuid(for: $0) == recordUUID }) else { return }
        let liveIdentity: DDCServiceMatcher.Identity? = CGDisplayIsBuiltin(liveID) == 1 ? nil : .init(
            vendor: CGDisplayVendorNumber(liveID), product: CGDisplayModelNumber(liveID),
            serial: CGDisplaySerialNumber(liveID), location: DDCService.shared.channelLocation(for: liveID)
        )
        var refused = wouldLeaveNoActiveDisplay(liveID)
        var unownedSmartDummyHold = await preMountSmartDummyIfNeeded(for: liveID, refused: &refused)
        defer {
            if unownedSmartDummyHold { VirtualDisplayService.shared.releaseLastPhysicalDisconnectHold() }
        }
        Self.log.notice("remembered disconnect for \(recordUUID, privacy: .public) id \(liveID, privacy: .public): \(refused ? "refused, it is the last active display" : "re-applying", privacy: .public)")
        var stillOnline = true
        var timedOut = false
        if !refused {
            let preCommitCheck = makeDisconnectPreCommitCheck(uuid: recordUUID, expectedDisplayID: liveID)
            let releaseHold = unownedSmartDummyHold
            unownedSmartDummyHold = false
            let counter = activeDisconnectCounter
            counter.withLock { $0 += 1 }
            let onTransactionFinished: @Sendable () -> Void = { @Sendable in
                counter.withLock { $0 = max(0, $0 - 1) }
                if releaseHold {
                    _ = Task { @MainActor in VirtualDisplayService.shared.releaseLastPhysicalDisconnectHold() }
                }
            }
            let outcome = await setEnabled(
                false,
                displayID: liveID,
                preCommitCheck: preCommitCheck,
                onTransactionFinished: onTransactionFinished
            )
            switch outcome {
            case .failure(.timedOut):
                timedOut = true
            case .failure(.wouldLeaveNoActiveDisplay):
                refused = true
            case .failure(.displayNotFound):
                return
            default:
                break
            }
            if !refused {
                startPassRestoreIfNeeded()
                stillOnline = !(await verifyOffline(displayID: liveID, timeout: 4.0))
                if stillOnline { stillOnline = !(await verifyOffline(displayID: liveID, timeout: 2.0)) }
            }
        }
        finalizeReapplyRemembered(
            recordUUID: recordUUID,
            liveID: liveID,
            liveIdentity: liveIdentity,
            stillOnline: stillOnline,
            timedOut: timedOut,
            refused: refused
        )
    }

    private func finalizeReapplyRemembered(
        recordUUID: String,
        liveID: CGDirectDisplayID,
        liveIdentity: DDCServiceMatcher.Identity?,
        stillOnline: Bool,
        timedOut: Bool,
        refused: Bool
    ) {
        guard let idx = disconnected.firstIndex(where: { $0.uuid == recordUUID }) else { return }
        if stillOnline, !timedOut, onlineDisplayIDs().contains(liveID) {
            Self.log.notice("record dropped for \(recordUUID, privacy: .public) id \(liveID, privacy: .public): still lit")
            if refused { park(disconnected[idx]) }
            disconnected.remove(at: idx)
        } else {
            clearStaleDisplayID(liveID, excluding: recordUUID)
            disconnected[idx].displayID = liveID
            if let liveIdentity { disconnected[idx].hardwareIdentity = liveIdentity }
        }
        saveDesired()
    }
}

// MARK: - Stranded recovery & blackout rescue

extension PhysicalDisplayToggleService {
    /// Recovery for a softReconnect the app died mid-toggle on (crash, force-quit).
    func recoverStrandedSoftReconnect() async {
        guard isSupported, !isDisconnectingPausedForTermination else { return }
        if strandedRecoveryInFlight {
            strandedRecoveryPending = true
            return
        }
        guard !pendingSoftReconnects().isEmpty || lingeringSleepGuard != nil else { return }
        strandedRecoveryInFlight = true
        defer { strandedRecoveryInFlight = false }
        repeat {
            strandedRecoveryPending = false
            for marker in pendingSoftReconnects() {
                guard !isDisconnectingPausedForTermination else { return }
                guard !softReconnectInFlight.contains(marker.uuid) else { continue }
                await recoverStrandedMarker(marker)
            }
            if lingeringSleepGuard != nil, pendingSoftReconnects().isEmpty {
                lingeringSleepGuard = nil
            }
        } while !isDisconnectingPausedForTermination
            && strandedRecoveryPending
            && (!pendingSoftReconnects().isEmpty || lingeringSleepGuard != nil)
    }

    private func onlinePhysicalDisplayUUIDs() -> Set<String> {
        Set(
            onlinePhysicalDisplayIDs()
                .filter { CGDisplayIsOnline($0) != 0 }
                .map { uuid(for: $0) }
        )
    }

    private func recoverStrandedMarker(_ marker: PendingSoftReconnect) async {
        guard !isDisconnectingPausedForTermination else { return }
        if PhysicalDisplayReconnectPolicy.shouldClearStrandedSoftReconnectMarker(
            markedUUID: marker.uuid,
            onlinePhysicalUUIDs: onlinePhysicalDisplayUUIDs(),
            isEvaluatingTermination: isDisconnectingPausedForTermination
        ) {
            removePendingSoftReconnect(marker.uuid)
            return
        }
        let onlineIDs = onlineDisplayIDs()
        guard let targetID = PhysicalDisplayReconnectPolicy.resolveStrandedSoftReconnectID(
            markedUUID: marker.uuid, savedDisplayID: marker.displayID,
            enumerated: enumeratedDisplays(), onlineIDs: onlineIDs
        ) else {
            // R7-3: Retain marker when WindowServer temporarily omits the display (placeholder
            // state or stale ID) so subsequent retries and quit rescue can still restore it.
            return
        }
        var recovered = false
        for _ in 0..<3 {
            guard !isDisconnectingPausedForTermination else { return }
            if case .success = await setEnabled(true, displayID: targetID),
               await verifyBackOnline(uuid: marker.uuid) {
                recovered = true
                break
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        if !recovered, !isDisconnectingPausedForTermination {
            await reenableUnintentionallyDisabled()
        }
        if PhysicalDisplayReconnectPolicy.shouldClearStrandedSoftReconnectMarker(
            markedUUID: marker.uuid,
            onlinePhysicalUUIDs: onlinePhysicalDisplayUUIDs(),
            isEvaluatingTermination: isDisconnectingPausedForTermination
        ) {
            removePendingSoftReconnect(marker.uuid)
        }
    }

    private func repollLimit(askedAt asked: DispatchTime) -> Int {
        guard let lastWake, lastWake + Self.wakeSettleSpan > asked else { return Self.settleRepolls }
        return Self.wakeSettleRepolls
    }

    /// Blackout rescue: re-enables a still-attached disconnected display (built-in first) when
    /// zero active displays remain. See docs/display-notes.md (restoreIfNoActiveDisplay).
    func restoreIfNoActiveDisplay() {
        guard isSupported, !disconnected.isEmpty else { return }
        if VirtualDisplayService.shared.isSmartDummyMounted && !canRestoreOpenLidBuiltin {
            Self.log.notice("restore skipped: Smart Dummy is mounted")
            return
        }
        let active = phantomAwareActiveDisplayCount()
        guard !restoreInFlight, active == 0 else {
            Self.log.notice("restore asked with \(self.disconnected.count, privacy: .public) record(s): \(active, privacy: .public) active display(s), in flight \(self.restoreInFlight, privacy: .public), standing down")
            return
        }
        restoreInFlight = true
        let asked = DispatchTime.now()
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self else { return }
            defer { self.restoreInFlight = false }
            var settled = self.phantomAwareActiveDisplayCount()
            var repolls = 0
            while settled == 0, repolls < self.repollLimit(askedAt: asked) {
                try? await Task.sleep(nanoseconds: Self.settleRepollInterval)
                guard !Task.isCancelled else { return }
                settled = self.phantomAwareActiveDisplayCount()
                repolls += 1
            }
            guard settled == 0 else {
                Self.log.notice("restore settled: \(settled, privacy: .public) active display(s) after 2 s and \(repolls, privacy: .public) re-poll(s), standing down")
                return
            }
            guard !self.screensAsleep else {
                Self.log.notice("screens asleep, restore stands down: \(self.disconnected.count, privacy: .public) record(s) kept")
                return
            }
            let restoreBuiltin = self.canRestoreOpenLidBuiltin
            guard !VirtualDisplayService.shared.isSmartDummyMounted || restoreBuiltin else {
                Self.log.notice("Smart Dummy mounted during settle window, restore stands down")
                return
            }
            Self.log.notice("no active display, restoring from \(self.disconnected.count, privacy: .public) record(s) after 2 s and \(repolls, privacy: .public) re-poll(s)")
            let smartDummyMounted = VirtualDisplayService.shared.isSmartDummyMounted
            let candidates = self.disconnected
                .filter { !smartDummyMounted || $0.isBuiltin == true }
                .map { record in (record, self.resolveCurrentID(for: record) ?? record.displayID) }
                .sorted { self.wasBuiltin($0.0, id: $0.1) && !self.wasBuiltin($1.0, id: $1.1) }
            for (record, _) in candidates {
                let allowDespiteDummy = record.isBuiltin == true && self.canRestoreOpenLidBuiltin
                let canProceed = !VirtualDisplayService.shared.isSmartDummyMounted || allowDespiteDummy
                guard !self.screensAsleep, canProceed, self.phantomAwareActiveDisplayCount() == 0 else { return }
                guard case .success = await self.reconnect(uuid: record.uuid, byUser: false) else { continue }
                self.park(record)
                for _ in 0..<20 {
                    if self.phantomAwareActiveDisplayCount() > 0 { return }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
            }
        }
    }
}

// MARK: - Soft reconnect

extension PhysicalDisplayToggleService {

    /// Disables then re-enables a display's framebuffer to force macOS to re-read a freshly
    /// written HiDPI override and re-enumerate modes, without a physical unplug. Leaves
    /// `disconnected` untouched (a re-enumeration blip, not a user disconnect); blinks even
    /// the sole active display, using a throwaway virtual display to block Clamshell Sleep on
    /// portables. See docs/display-notes.md (softReconnect).
    @discardableResult
    func softReconnect(_ display: DisplayInfo) async -> Bool {
        await connectionQueue.run { await self.performSoftReconnect(display) }
    }

    private func performSoftReconnect(_ display: DisplayInfo) async -> Bool {
        guard isSupported, !isDisconnectingPausedForTermination else { return false }
        let blinkUUID = display.displayUUID
        // All blinks share the same temporary virtual display identity.
        guard softReconnectInFlight.isEmpty, !strandedRecoveryInFlight,
              !isDisconnected(uuid: blinkUUID) else { return false }
        softReconnectInFlight.insert(blinkUUID)
        var recoveringLateDisable = false
        var holdingSmartDummy = false
        defer {
            if !recoveringLateDisable {
                softReconnectInFlight.remove(blinkUUID)
                if holdingSmartDummy {
                    VirtualDisplayService.shared.releaseLastPhysicalDisconnectHold()
                }
            }
        }
        // R2-4: Never fall back to a stale display.displayID if blinkUUID is no longer online.
        guard let startID = onlineID(for: blinkUUID) else {
            Self.log.notice("soft reconnect refused: \(blinkUUID, privacy: .public) is no longer online")
            return false
        }
        let previousMode = CGDisplayCopyDisplayMode(startID)
        let previousVRR = previousMode.flatMap { currentIsVariableRefresh(for: startID, modeID: $0.ioDisplayModeID) }
        // R3-4: Whenever <=1 physical display is online, ALWAYS acquire the Smart Dummy hold
        // regardless of whether Smart Dummy is currently mounted, keeping it pinned until settled.
        if onlinePhysicalDisplayCount() <= 1 {
            await VirtualDisplayService.shared.acquireLastPhysicalDisconnectHold()
            holdingSmartDummy = true
        }
        guard let (sleepGuard, guardReady) = await prepareBlinkSleepGuard(for: startID), guardReady else {
            return false
        }
        defer { withExtendedLifetime(sleepGuard) {} }
        Self.log.notice("soft reconnect blink: \(blinkUUID, privacy: .public) id \(startID, privacy: .public)")
        addPendingSoftReconnect(blinkUUID, displayID: startID)
        let (lateDisable, continuation) = AsyncStream<Result<Void, ToggleError>>.makeStream()
        let preCommitCheck = makeSoftReconnectPreCommitCheck(
            uuid: blinkUUID,
            expectedDisplayID: startID,
            blinkSleepGuardDisplayID: sleepGuard?.displayID,
            requiresSleepGuardWhenSoleDisplay: Self.hasBattery
        )
        let counter = activeDisconnectCounter
        counter.withLock { $0 += 1 }
        let onDisableFinished: @Sendable () -> Void = { @Sendable in
            counter.withLock { $0 = max(0, $0 - 1) }
        }
        let disabled = await setEnabled(
            false,
            displayID: startID,
            preCommitCheck: preCommitCheck,
            onLateCompletion: {
                continuation.yield($0)
                continuation.finish()
            },
            onTransactionFinished: onDisableFinished
        )
        if case .failure(.timedOut) = disabled {
            recoveringLateDisable = true
            if let sleepGuard { lingeringSleepGuard = sleepGuard }
            recoverAfterLateDisable(
                lateDisable,
                uuid: blinkUUID,
                displayID: startID,
                releaseSmartDummyHold: holdingSmartDummy
            )
            return false
        }
        continuation.finish()
        guard case .success = disabled else {
            removePendingSoftReconnect(blinkUUID)
            return false
        }
        await ReconfigEvents.shared.next(for: startID, matching: .removeFlag, timeout: 0.9)
        let backOnline = await reenableBlinkedDisplay(uuid: blinkUUID, startID: startID)
        guard backOnline else {
            if sleepGuard != nil { lingeringSleepGuard = sleepGuard }
            return false
        }
        removePendingSoftReconnect(blinkUUID)
        if let previousMode, let backID = onlineID(for: blinkUUID) {
            await restoreBlinkMode(previousMode, isVariableRefresh: previousVRR, displayID: backID)
        }
        return true
    }

    private func prepareBlinkSleepGuard(for startID: CGDirectDisplayID) async -> (CGVirtualDisplay?, Bool)? {
        guard needsBlinkSleepGuard(for: startID) else { return (nil, true) }
        var sleepGuard = lingeringSleepGuard
        lingeringSleepGuard = nil
        if sleepGuard == nil { sleepGuard = await makeBlinkSleepGuard() }
        guard let sleepGuard else { return nil }
        return (sleepGuard, true)
    }

    private func needsBlinkSleepGuard(for displayID: CGDirectDisplayID) -> Bool {
        Self.hasBattery && CGDisplayIsActive(displayID) != 0 && physicalActiveDisplayCount() <= 1
            && !VirtualDisplayService.shared.isSmartDummyMounted
    }

    /// Runs SLSConfigureDisplayEnabled inside a CG transaction with `.permanently` (matching
    /// Lunar BlackOut, screen_tune, BetterDisplay), which is what makes the disconnect stick.
    /// When `preCommitCheck` is provided, it runs INSIDE `CGHelpers.runWithTimeout` immediately
    /// before `CGBeginDisplayConfiguration` while DDC hold is active, eliminating any actor-hop
    /// TOCTOU window (R2-4).
    func setEnabled(
        _ enabled: Bool,
        displayID: CGDirectDisplayID,
        preCommitCheck: (@Sendable () -> ToggleError?)? = nil,
        onLateCompletion: (@Sendable (Result<Void, ToggleError>) -> Void)? = nil,
        onTransactionFinished: (@Sendable () -> Void)? = nil
    ) async -> Result<Void, ToggleError> {
        let action = enabled ? "enable" : "disable"
        let waited = DispatchTime.now()
        // No DDC traffic while this transaction runs: WindowServer's enable can wait behind an
        // in-flight I2C read and freeze the whole machine with it (issue #33).
        // See docs/display-notes.md (PhysicalDisplayToggleService).
        let releaseDDC = await DDCService.shared.hold()
        let heldMs = Self.millisSince(waited)
        if heldMs > Self.slowOpThresholdMs {
            Self.log.notice("\(action, privacy: .public) \(displayID, privacy: .public): waited \(Int(heldMs), privacy: .public) ms for DDC to go idle")
        }
        let result: Result<Void, ToggleError> = await CGHelpers.runWithTimeout(
            seconds: 10, fallback: .failure(.timedOut), onLateCompletion: onLateCompletion
        ) {
            // Released when the transaction returns, which can be after the wrapper gave up:
            // DDC and Smart Dummy hold must stay parked while a late commit is still in WindowServer.
            defer {
                releaseDDC()
                onTransactionFinished?()
            }
            if let refusal = preCommitCheck?() {
                Self.log.notice("\(action, privacy: .public) \(displayID, privacy: .public): refused at pre-commit boundary (\(refusal.description, privacy: .public))")
                return .failure(refusal)
            }
            var config: CGDisplayConfigRef?
            guard CGBeginDisplayConfiguration(&config) == .success, let cfg = config else {
                Self.log.error("\(action, privacy: .public) \(displayID, privacy: .public): CGBeginDisplayConfiguration failed")
                return .failure(.configurationFailed(.failure))
            }
            let setErr = SLSConfigureDisplayEnabled(cfg, displayID, enabled)
            guard setErr == .success else {
                CGCancelDisplayConfiguration(cfg)
                Self.log.error("\(action, privacy: .public) \(displayID, privacy: .public): SLSConfigureDisplayEnabled failed \(setErr.rawValue, privacy: .public)")
                return .failure(.configurationFailed(setErr))
            }
            // The call that can block: keeps running after the 10s wrapper gives up (it can
            // only stop waiting, not cancel), and WindowServer holding it can stall the whole
            // machine, not just Crisp (issue #33). Timed unconditionally for captures.
            let committing = DispatchTime.now()
            let complete = CGCompleteDisplayConfiguration(cfg, .permanently)
            let commitMs = Self.millisSince(committing)
            guard complete == .success else {
                Self.log.error("\(action, privacy: .public) \(displayID, privacy: .public): commit failed \(complete.rawValue, privacy: .public) after \(Int(commitMs), privacy: .public) ms")
                return .failure(.configurationFailed(complete))
            }
            if commitMs > Self.slowOpThresholdMs {
                Self.log.notice("slow \(action, privacy: .public) \(displayID, privacy: .public): commit took \(Int(commitMs), privacy: .public) ms")
            }
            return .success(())
        }
        // Not the same as what WindowServer will actually do: on a wrapper timeout this
        // reports failure at ~10000ms while the commit keeps running.
        let waitedMs = Self.millisSince(waited)
        if case .failure = result {
            Self.log.notice("\(action, privacy: .public) \(displayID, privacy: .public): reported failure after \(Int(waitedMs), privacy: .public) ms")
        } else {
            Self.log.notice("\(action, privacy: .public) \(displayID, privacy: .public): reported success after \(Int(waitedMs), privacy: .public) ms")
        }
        return result
    }
}

// MARK: - Parked record and persistence

extension PhysicalDisplayToggleService {
    func park(_ record: DisconnectedDisplay) {
        guard record.isBuiltin == true, record.companions?.isEmpty == false else { return }
        Self.log.notice("parked disconnect for \(record.uuid, privacy: .public), re-applies with \(record.companions?.count ?? 0, privacy: .public) external(s)")
        setParked(record)
    }

    /// Turning the Tools switch off also ends what it set up.
    func clearParked() {
        setParked(nil)
        standDownUntilUndock = false
    }

    /// Called on every refresh and when the Tools switch turns on. Waits 4 s (a display link
    /// handshake runs 2 to 4 s) and looks again before acting, so a dock that is still
    /// settling does not count.
    func reapplyParkedIfDocked() {
        if standDownUntilUndock, !viewableActiveDisplays().contains(where: { CGDisplayIsBuiltin($0) != 1 }) {
            standDownUntilUndock = false
        }
        guard isSupported, !parkedReapplyInFlight, let target = dockTarget(),
              dockedExternal(builtinUUID: target.uuid, companions: target.companions) != nil else { return }
        parkedReapplyInFlight = true
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard let self else { return }
            defer { self.parkedReapplyInFlight = false }
            guard let now = self.dockTarget(), now.uuid == target.uuid,
                  let external = self.dockedExternal(builtinUUID: now.uuid, companions: now.companions),
                  let display = self.displayManager?.displays.first(where: { $0.displayUUID == now.uuid })
            else { return }
            let source = now.companions == nil ? "the switch" : "the parked record"
            Self.log.notice("built-in \(now.uuid, privacy: .public) off again by \(source, privacy: .public): \(external, privacy: .public) is active")
            if case .failure(let error) = await self.disconnect(display) {
                Self.log.notice("built-in \(now.uuid, privacy: .public) off again refused: \(error.description, privacy: .public)")
            }
        }
    }

    /// The built-in to switch off and which externals count: any (nil) with the Tools switch
    /// on, otherwise the parked record's own.
    private func dockTarget() -> (uuid: String, companions: Set<String>?)? {
        if SettingsService.shared.disconnectBuiltinWhenDocked {
            guard !standDownUntilUndock,
                  let builtin = displayManager?.displays.first(where: { $0.isBuiltin }) else { return nil }
            return (builtin.displayUUID, nil)
        }
        guard let parked else { return nil }
        return (parked.uuid, Set(parked.companions ?? []))
    }

    /// An external that counts, when the built-in is lit and the rescue's own phantom-aware
    /// count sees at least one display besides it: a #112 phantom at wake carries a real
    /// external's UUID and must not switch the built-in off.
    private func dockedExternal(builtinUUID: String, companions: Set<String>?) -> String? {
        guard let builtinID = onlineDisplayIDs().first(where: { uuid(for: $0) == builtinUUID }),
              CGDisplayIsActive(builtinID) != 0,
              phantomAwareActiveDisplayCount() >= 2 else { return nil }
        return viewableActiveDisplays().filter { $0 != builtinID }.map { uuid(for: $0) }
            .first { companions?.contains($0) ?? true }
    }

    private func setParked(_ record: DisconnectedDisplay?) {
        parked = record
        if let record, let data = try? JSONEncoder().encode(record) {
            UserDefaults.standard.set(data, forKey: parkedKey)
        } else {
            UserDefaults.standard.removeObject(forKey: parkedKey)
        }
    }

    private func loadParked() {
        guard let data = UserDefaults.standard.data(forKey: parkedKey) else { return }
        parked = try? JSONDecoder().decode(DisconnectedDisplay.self, from: data)
    }
}

// MARK: - Late commits

extension PhysicalDisplayToggleService {
    /// How long a timed-out change is watched before the record is left as it is.
    private static let lateCommitWindow: TimeInterval = 30

    private func clearStaleDisplayID(_ id: CGDirectDisplayID, excluding uuid: String) {
        PhysicalDisplayReconnectPolicy.clearConflictingDisplayIDs(
            in: &disconnected, claimedDisplayID: id, claimingUUID: uuid, uuid: \.uuid, displayID: \.displayID
        )
    }

    private func remember(_ snapshot: DisconnectedDisplay) {
        clearStaleDisplayID(snapshot.displayID, excluding: snapshot.uuid)
        disconnected.removeAll { $0.uuid == snapshot.uuid }
        disconnected.append(snapshot)
        saveDesired()
        if parked?.uuid == snapshot.uuid { setParked(nil) }
    }
}
