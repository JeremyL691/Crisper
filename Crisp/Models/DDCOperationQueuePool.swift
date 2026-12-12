import Foundation
import CoreGraphics

/// Keeps DDC operations serial per physical display without coupling displays.
final class DDCOperationQueuePool: @unchecked Sendable {
    /// One outstanding `hold`; a reference type so release only signals the
    /// queues its own hold parked. Unchecked: fields are immutable or move
    /// only under the pool's lock.
    private final class Hold: @unchecked Sendable {
        let gate = DispatchSemaphore(value: 0)
        /// Optional safety cap for parked queues; `nil` waits indefinitely until explicit release (R4-7).
        let timeout: TimeInterval?
        var parked = 0

        init(timeout: TimeInterval?) { self.timeout = timeout }

        func waitOnGate() {
            if let timeout {
                _ = gate.wait(timeout: .now() + timeout)
            } else {
                gate.wait()
            }
        }
    }

    private let lock = NSLock()
    /// Kept for process lifetime: a reused displayID must land on the same
    /// queue, or a new operation could overlap an in-flight one.
    private var queues: [CGDirectDisplayID: DispatchQueue] = [:]
    private var activeHolds: [Hold] = []

    func queue(for displayID: CGDirectDisplayID) -> DispatchQueue {
        lock.lock()
        if let queue = queues[displayID] {
            lock.unlock()
            return queue
        }
        let queue = DispatchQueue(
            label: "com.crisp.ddc.\(displayID)",
            qos: .userInitiated
        )
        // R5-6: Enqueue all active hold barriers onto the newly created serial queue INSIDE the
        // lock BEFORE publishing `queues[displayID]`, preventing hotplug callers from racing ahead.
        for hold in activeHolds {
            hold.parked += 1
            queue.async { hold.waitOnGate() }
        }
        queues[displayID] = queue
        lock.unlock()
        return queue
    }

    /// Parks every per-display queue, present and future, until the returned closure
    /// runs; `onIdle` fires once queued work drains, so the caller knows I2C is free.
    /// Each queue gives up after `timeout` so a lost release cannot wedge DDC.
    func hold(timeout: TimeInterval, onIdle: @escaping () -> Void) -> @Sendable () -> Void {
        hold(safetyTimeout: timeout, onIdle: onIdle)
    }

    private func hold(safetyTimeout: TimeInterval?, onIdle: @escaping () -> Void) -> @Sendable () -> Void {
        let hold = Hold(timeout: safetyTimeout)
        lock.lock()
        activeHolds.append(hold)
        let existing = Array(queues.values)
        hold.parked = existing.count
        lock.unlock()

        let idle = DispatchGroup()
        for queue in existing {
            idle.enter()
            queue.async {
                idle.leave()
                hold.waitOnGate()
            }
        }
        idle.notify(queue: DispatchQueue.global(qos: .userInitiated), execute: onIdle)

        return { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let parked = hold.parked
            hold.parked = 0
            self.activeHolds.removeAll { $0 === hold }
            self.lock.unlock()
            for _ in 0..<parked { hold.gate.signal() }
        }
    }

    /// R4-7: Separates lock acquisition timeout (`acquireTimeout`) from hold lifetime.
    /// Waits at most `acquireTimeout` for existing DDC work to drain; once acquired, queues stay
    /// paused indefinitely until the returned release closure is explicitly invoked (never expiring
    /// at `acquireTimeout`). If acquisition times out, immediately releases and returns `nil`.
    func holdSync(acquireTimeout: TimeInterval) -> (@Sendable () -> Void)? {
        let clampedAcquire = max(0.05, acquireTimeout)
        let idle = DispatchSemaphore(value: 0)
        let release = hold(safetyTimeout: nil) { idle.signal() }
        if idle.wait(timeout: .now() + clampedAcquire) == .success {
            return release
        }
        release()
        return nil
    }
}
