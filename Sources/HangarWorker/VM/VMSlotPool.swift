import Foundation
import Synchronization

/// Which slots are free. Shared by the job runner, the disk sweep and `VMImageKeeper`, which holds one while it builds
/// an image or saves a slot's state: macOS runs two macOS VMs at once, so its VM takes a job's place.
public final class VMSlotPool: Sendable {
    private struct State {
        var busy: Set<Int> = []
        /// The slots of `busy` the worker's own work holds.
        var maintenance: Set<Int> = []
        /// The worker's own work waits for a slot: the next one that comes free is not a job's.
        var reserved = false
    }

    private let state = Mutex(State())
    public let count: Int

    public init(count: Int) { self.count = count }

    /// The lowest free slot, now taken by a job; nil when all are busy, or the last free one is reserved.
    public func acquire() -> Int? {
        state.withLock { state in
            let free = (0..<count).filter { !state.busy.contains($0) }
            guard let slot = free.first, free.count > (state.reserved ? 1 : 0) else { return nil }
            state.busy.insert(slot)
            return slot
        }
    }

    /// Takes `slot` if it is free and nothing waits for one.
    public func acquire(_ slot: Int) -> Bool {
        state.withLock { !$0.reserved && $0.busy.insert(slot).inserted }
    }

    /// A free slot for the worker's own work. With none free it reserves the next one, so a queue of jobs cannot keep
    /// the work waiting for ever: call it again until it returns a slot, or `cancelReservation`.
    public func acquireForMaintenance() -> Int? {
        state.withLock { state in
            guard let slot = (0..<count).first(where: { !state.busy.contains($0) }) else {
                state.reserved = true
                return nil
            }
            state.reserved = false
            state.busy.insert(slot)
            state.maintenance.insert(slot)
            return slot
        }
    }

    /// `slot` itself for the worker's own work, if it is free now.
    public func acquireForMaintenance(_ slot: Int) -> Bool {
        state.withLock { state in
            guard !state.reserved, state.busy.insert(slot).inserted else { return false }
            state.maintenance.insert(slot)
            return true
        }
    }

    public func cancelReservation() { state.withLock { $0.reserved = false } }

    public func release(_ slot: Int) {
        state.withLock {
            $0.busy.remove(slot)
            $0.maintenance.remove(slot)
        }
    }

    public var freeCount: Int { state.withLock { count - $0.busy.count } }

    /// Slots the worker's own work holds or has reserved: no job gets them, and one waiting for a slot waits longer.
    public var maintenanceCount: Int { state.withLock { $0.maintenance.count + ($0.reserved ? 1 : 0) } }
}
