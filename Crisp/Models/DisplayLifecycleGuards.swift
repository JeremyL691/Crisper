import CoreGraphics
import Darwin
import Foundation

/// Tracks per-display delayed async tasks (`300ms` gamma/brightness, `3s` DDC refresh, details)
/// by `(displayID, displayUUID)` so hotplug removals or `CGDirectDisplayID` reuse immediately
/// cancel stale work before it can write onto a different panel (P2-4).
@MainActor
final class DisplayTaskTracker {
    private struct Entry {
        let uuid: String
        var tasks: [Task<Void, Never>]
    }

    private var entries: [CGDirectDisplayID: Entry] = [:]

    var trackedDisplayIDs: Set<CGDirectDisplayID> {
        Set(entries.keys)
    }

    func activeTaskCount(for displayID: CGDirectDisplayID) -> Int {
        entries[displayID]?.tasks.count ?? 0
    }

    /// Registers `task` under `(displayID, uuid)`. If `displayID` previously belonged to a
    /// different UUID, cancels all tasks for the old identity first.
    func register(task: Task<Void, Never>, for displayID: CGDirectDisplayID, uuid: String) {
        if let existing = entries[displayID], existing.uuid != uuid {
            existing.tasks.forEach { $0.cancel() }
            entries[displayID] = Entry(uuid: uuid, tasks: [task])
            return
        }
        var entry = entries[displayID] ?? Entry(uuid: uuid, tasks: [])
        entry.tasks.append(task)
        entries[displayID] = entry
    }

    /// Cancels and drops tasks for any display that is no longer online or whose UUID changed
    /// while reusing the same `CGDirectDisplayID`. Returns the invalidated display IDs.
    @discardableResult
    func reconcile(onlineDisplays: [(id: CGDirectDisplayID, uuid: String)]) -> Set<CGDirectDisplayID> {
        let onlineByID = Dictionary(uniqueKeysWithValues: onlineDisplays.map { ($0.id, $0.uuid) })
        var invalidated: Set<CGDirectDisplayID> = []
        for (id, entry) in entries where onlineByID[id] != entry.uuid {
            entry.tasks.forEach { $0.cancel() }
            invalidated.insert(id)
        }
        for id in invalidated {
            entries.removeValue(forKey: id)
        }
        return invalidated
    }

    func cancel(for displayID: CGDirectDisplayID) {
        guard let entry = entries.removeValue(forKey: displayID) else { return }
        entry.tasks.forEach { $0.cancel() }
    }

    func cancelAll() {
        for entry in entries.values {
            entry.tasks.forEach { $0.cancel() }
        }
        entries.removeAll()
    }

    static func isDisplayStillCurrent(
        id: CGDirectDisplayID,
        uuid: String,
        onlineDisplays: [(id: CGDirectDisplayID, uuid: String)]
    ) -> Bool {
        onlineDisplays.contains { $0.id == id && $0.uuid == uuid }
    }
}

/// Thread-safe generation and identity guard for `GammaService` fade animations (P2-4).
/// Prevents an in-flight fade callback from writing to a removed display or to a new monitor
/// that reused the same `CGDirectDisplayID`.
final class GammaFadeGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var generations: [CGDirectDisplayID: UInt64] = [:]
    private var activeUUIDs: [CGDirectDisplayID: String] = [:]

    func beginFade(displayID: CGDirectDisplayID, uuid: String) -> UInt64 {
        lock.withLock {
            let next = (generations[displayID] ?? 0) &+ 1
            generations[displayID] = next
            activeUUIDs[displayID] = uuid
            return next
        }
    }

    func invalidate(displayID: CGDirectDisplayID) {
        lock.withLock {
            generations[displayID] = (generations[displayID] ?? 0) &+ 1
            activeUUIDs.removeValue(forKey: displayID)
        }
    }

    func invalidateAll() {
        lock.withLock {
            for id in Set(generations.keys).union(activeUUIDs.keys) {
                generations[id] = (generations[id] ?? 0) &+ 1
            }
            activeUUIDs.removeAll()
        }
    }

    func isValid(
        displayID: CGDirectDisplayID,
        uuid: String,
        generation: UInt64,
        currentUUIDForDisplay: (CGDirectDisplayID) -> String?
    ) -> Bool {
        let tokenMatches = lock.withLock {
            generations[displayID] == generation && activeUUIDs[displayID] == uuid
        }
        guard tokenMatches else { return false }
        return currentUUIDForDisplay(displayID) == uuid
    }
}

/// Enforces Crisper's quit-time teardown order (P2-2 / R2-6): Keep Awake and ClamshellGuard MUST
/// restore normal sleep (`pmset disablesleep 0` + Selector 12) BEFORE ALL display configuration
/// transactions (including `MirroredMode.teardownAll` and physical quit rescue), so a wedged
/// WindowServer commit can never starve sleep recovery. Proactively destroys Smart Dummy ONLY
/// when at least one physical display is confirmed online (or no rescue was needed).
enum AppTerminationSequence {
    @discardableResult
    static func run(
        shutdownKeepAwake: () -> Void,
        shutdownClamshellGuard: () -> Void,
        teardownMirrors: () -> Void,
        restorePhysicalDisplay: () -> Bool,
        shutdownVirtualDisplay: () -> Void
    ) -> Bool {
        shutdownKeepAwake()
        shutdownClamshellGuard()
        teardownMirrors()
        let physicalConfirmed = restorePhysicalDisplay()
        if physicalConfirmed {
            shutdownVirtualDisplay()
        }
        return physicalConfirmed
    }
}

/// Pure pre-quit gate deciding whether termination must wait/rescue a physical display (R4-4 / R5-4 / R6-2).
/// Any in-flight disconnect commit, `softReconnect`, or active Smart Dummy hold ALWAYS requires
/// waiting/verification (even if `onlinePhysicalCount > 0` right this millisecond), while settled
/// state requires rescue whenever `onlinePhysicalCount == 0` with either `disconnected` records or
/// persisted stranded `softReconnect` markers.
enum QuitPhysicalRescueGate {
    static func needsRescue(
        isSupported: Bool,
        onlinePhysicalCount: Int,
        hasDisconnectedRecords: Bool,
        hasStrandedSoftReconnects: Bool = false,
        hasSoftReconnectInFlight: Bool,
        activeDisconnectTransactionCount: Int,
        hasActiveSmartDummyHold: Bool
    ) -> Bool {
        guard isSupported else { return false }
        if hasSoftReconnectInFlight || activeDisconnectTransactionCount > 0 || hasActiveSmartDummyHold {
            return true
        }
        return onlinePhysicalCount == 0 && (hasDisconnectedRecords || hasStrandedSoftReconnects)
    }
}

/// Pure pre-quit decision invoked from `NSApplicationDelegate.applicationShouldTerminate` (R3-6 / R4-6 / R6-2):
/// 1) Runs reversible pre-termination sleep safety (`prepareKeepAwake` + `prepareClamshellGuard`) FIRST;
/// 2) When in-flight display transactions or disconnected/stranded physical displays require waiting
///    or rescue, runs asynchronously (under `.terminateLater` so `@MainActor` hold release never
///    deadlocks);
/// 3) On rescue failure: rolls back via `resumeAfterCancel`, alerts via `onRescueFailed`, and returns
///    `.terminateCancel` so Smart Dummy, Keep Awake, and ClamshellGuard remain 100% operational;
/// 4) Once safe to terminate: runs irreversible `finalizeKeepAwake` + `finalizeClamshellGuard` and
///    returns `.terminateNow`.
enum AppShouldTerminateDecision: Equatable, Sendable {
    case terminateNow
    case terminateCancel
}

enum AppShouldTerminateCoordinator {
    struct Actions {
        var prepareKeepAwake: () -> Void
        var prepareClamshellGuard: () -> Void
        var needsPhysicalRescue: () -> Bool
        var rescuePhysicalDisplayAndVerifyOnline: () -> Bool
        var finalizeKeepAwake: () -> Void
        var finalizeClamshellGuard: () -> Void
        var resumeAfterCancel: () -> Void
        var onRescueFailed: () -> Void
    }

    @MainActor
    struct AsyncActions {
        var prepareKeepAwake: () -> Void
        var prepareClamshellGuard: () -> Void
        var needsPhysicalRescue: () -> Bool
        var waitAndRescuePhysicalDisplay: () async -> Bool
        var finalizeKeepAwake: () -> Void
        var finalizeClamshellGuard: () -> Void
        var resumeAfterCancel: () -> Void
        var onRescueFailed: () -> Void
    }

    /// R7-2: Schedules termination on the main CFRunLoop (common modes) instead of invoking
    /// `NSApp.terminate(nil)` directly inside a `DispatchQueue.main` callback, so entering
    /// `.terminateLater` modal tracking never blocks `_dispatch_main_queue_callback_4CF`.
    static func scheduleTerminationOnMainRunLoop(_ terminate: @escaping @Sendable () -> Void) {
        let mainRunLoop = CFRunLoopGetMain()
        CFRunLoopPerformBlock(mainRunLoop, CFRunLoopMode.commonModes.rawValue) {
            terminate()
        }
        CFRunLoopWakeUp(mainRunLoop)
    }

    static func evaluate(_ actions: Actions) -> AppShouldTerminateDecision {
        actions.prepareKeepAwake()
        actions.prepareClamshellGuard()
        if actions.needsPhysicalRescue(), !actions.rescuePhysicalDisplayAndVerifyOnline() {
            actions.resumeAfterCancel()
            actions.onRescueFailed()
            return .terminateCancel
        }
        actions.finalizeKeepAwake()
        actions.finalizeClamshellGuard()
        return .terminateNow
    }

    /// R6-2: Async variant used with `.terminateLater` so waiting for in-flight disconnects and
    /// `@MainActor` Smart Dummy hold releases yields the main run loop instead of deadlocking.
    @MainActor
    static func evaluateAsync(_ actions: AsyncActions) async -> AppShouldTerminateDecision {
        actions.prepareKeepAwake()
        actions.prepareClamshellGuard()
        if actions.needsPhysicalRescue() {
            let ok = await actions.waitAndRescuePhysicalDisplay()
            if !ok {
                actions.resumeAfterCancel()
                actions.onRescueFailed()
                return .terminateCancel
            }
        }
        actions.finalizeKeepAwake()
        actions.finalizeClamshellGuard()
        return .terminateNow
    }

    static func evaluate(
        shutdownKeepAwake: () -> Void,
        shutdownClamshellGuard: () -> Void,
        needsPhysicalRescue: () -> Bool,
        rescuePhysicalDisplayAndVerifyOnline: () -> Bool,
        onRescueFailed: () -> Void
    ) -> AppShouldTerminateDecision {
        shutdownKeepAwake()
        shutdownClamshellGuard()
        if needsPhysicalRescue(), !rescuePhysicalDisplayAndVerifyOnline() {
            onRescueFailed()
            return .terminateCancel
        }
        return .terminateNow
    }
}

/// Pure coordination helper for synchronous quit-time physical display rescue (R2-6 / R3-6):
/// refuses to invoke `CGCompleteDisplayConfiguration` whenever the bounded DDC hold fails/times out,
/// and requires live CoreGraphics UUID online confirmation after commit before returning `true`.
enum PhysicalDisplayQuitRescuePolicy {
    static func execute(
        acquireDDCHold: () -> (() -> Void)?,
        commitEnable: () -> Bool
    ) -> Bool {
        guard let releaseDDC = acquireDDCHold() else {
            return false
        }
        defer { releaseDDC() }
        return commitEnable()
    }

    static func executeAndVerifyOnline(
        acquireDDCHold: () -> (() -> Void)?,
        commitEnable: () -> String?,
        verifyUUIDOnline: (_ uuid: String) -> Bool
    ) -> Bool {
        guard let releaseDDC = acquireDDCHold() else {
            return false
        }
        let restoredUUID: String? = {
            defer { releaseDDC() }
            return commitEnable()
        }()
        guard let restoredUUID else {
            return false
        }
        return verifyUUIDOnline(restoredUUID)
    }
}

/// Evaluates whether a queued `CrispControlServer` connection mutation should still execute once
/// it reaches the front of `connectionChain`, preventing stale timed-out or disconnected clients
/// from firing late destructive display changes (P2-5).
enum CrispControlQueueGate {
    enum Decision: Equatable, Sendable {
        case execute
        case skippedTimedOut
        case skippedClientDisconnected
    }

    static func evaluate(
        now: CFAbsoluteTime,
        deadline: CFAbsoluteTime,
        isClientAlive: () -> Bool
    ) -> Decision {
        if now >= deadline {
            return .skippedTimedOut
        }
        if !isClientAlive() {
            return .skippedClientDisconnected
        }
        return .execute
    }

    /// Non-blocking liveness probe for a Unix domain stream socket using `poll` + `MSG_PEEK`.
    /// Returns `true` for in-process callers (`fd < 0`) and for connected peers still awaiting a reply;
    /// returns `false` once the peer closes/disconnects (`POLLHUP`/`POLLERR`/`POLLNVAL` or EOF peek).
    static func isSocketClientAlive(_ fd: Int32) -> Bool {
        guard fd >= 0 else { return true }
        var pfd = pollfd(
            fd: fd,
            events: Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL),
            revents: 0
        )
        let rc = Darwin.poll(&pfd, 1, 0)
        if rc < 0 {
            return errno == EINTR
        }
        if rc == 0 {
            return true
        }
        if (pfd.revents & Int16(POLLERR | POLLNVAL)) != 0 {
            return false
        }
        if (pfd.revents & Int16(POLLHUP | POLLIN)) != 0 {
            var byte: UInt8 = 0
            let peek = Darwin.recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
            if peek == 0 {
                return false
            }
            if peek < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR {
                    return (pfd.revents & Int16(POLLHUP)) == 0
                }
                return false
            }
        }
        return true
    }
}
