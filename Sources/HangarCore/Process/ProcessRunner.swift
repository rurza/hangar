import Foundation
import Synchronization

public struct ProcessCommand: Sendable, Equatable {
    public var executable: String
    public var arguments: [String]
    /// The complete environment of the child; nothing is inherited.
    public var environment: [String: String]
    public var currentDirectory: String?
    /// Sends stderr to /dev/null, for tools whose stdout is parsed (JSON from `simctl` or `xcresulttool`).
    public var discardsStandardError: Bool
    /// Written to the child's standard input, which is then closed; nil gives it /dev/null. For a password a tool
    /// would otherwise take on its command line (`security -i`).
    public var standardInput: SensitiveText?
    /// Where the child's process group goes when processes of it outlive the child (a script's `server &`), to be
    /// stopped with the job.
    public var leftovers: ProcessGroups?

    public init(
        executable: String, arguments: [String], environment: [String: String] = [:], currentDirectory: String? = nil,
        discardsStandardError: Bool = false, standardInput: SensitiveText? = nil, leftovers: ProcessGroups? = nil
    ) {
        self.leftovers = leftovers
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.currentDirectory = currentDirectory
        self.discardsStandardError = discardsStandardError
        self.standardInput = standardInput
    }
}

public struct ProcessOutcome: Sendable, Equatable {
    public var exitCode: Int32
    /// Every output line, joined with `\n`.
    public var output: String

    public init(exitCode: Int32, output: String) {
        self.exitCode = exitCode
        self.output = output
    }
}

/// Every external tool (git, xcodebuild, hooks, codesign) runs through this seam.
/// stdout and stderr are merged and delivered line by line, in order of arrival (stderr is dropped instead when the
/// command `discardsStandardError`).
public protocol ProcessRunner: Sendable {
    func run(_ command: ProcessCommand, onLine: @escaping @Sendable (String) -> Void) async throws -> ProcessOutcome
}

extension ProcessRunner {
    /// `command`'s outcome, or nil when it takes longer than `limit`: it is stopped then.
    public func run(_ command: ProcessCommand, limit: Duration, clock: any Clock<Duration>) async throws -> ProcessOutcome? {
        try await withThrowingTaskGroup(of: ProcessOutcome?.self) { group in
            group.addTask { try await run(command, onLine: { _ in }) }
            group.addTask {
                try await clock.sleep(for: limit)
                return nil
            }
            defer { group.cancelAll() }
            return try await group.next() ?? nil
        }
    }
}

/// Process groups whose leader exited while other processes of them still ran: what a job's scripts left behind.
/// `Process` starts every child in a process group of its own, so a group is the child and what it started.
public final class ProcessGroups: Sendable, Equatable {
    private let groups = Mutex<[pid_t]>([])

    public init() {}

    func add(_ group: pid_t) { groups.withLock { $0.append(group) } }

    /// Sends SIGTERM to every group that still has a process, then SIGKILL to those still there after `grace`.
    /// Returns how many groups had processes left.
    @discardableResult
    public func stopAll(grace: Duration = .seconds(2)) async -> Int {
        let alive = groups.withLock { groups in
            defer { groups.removeAll() }
            return groups
        }.filter(Self.hasProcesses)
        guard !alive.isEmpty else { return 0 }
        for group in alive { kill(-group, SIGTERM) }
        let deadline = ContinuousClock.now + grace
        while ContinuousClock.now < deadline, alive.contains(where: Self.hasProcesses) {
            try? await Task.sleep(for: .milliseconds(50))
        }
        for group in alive where Self.hasProcesses(group) { kill(-group, SIGKILL) }
        return alive.count
    }

    static func hasProcesses(_ group: pid_t) -> Bool { kill(-group, 0) == 0 }

    public static func == (lhs: ProcessGroups, rhs: ProcessGroups) -> Bool { lhs === rhs }
}

/// Runs a real child process with Foundation `Process`.
///
/// An executable that is not an absolute path is resolved through `/usr/bin/env` using the child's own `PATH`.
/// On task cancellation the child's process group gets SIGTERM, then SIGKILL after a grace period, and
/// `CancellationError` is thrown.
///
/// After the child exits, the pipe is read to its end, but a process the child left running that keeps it open
/// cannot hold the run: it ends once the pipe sat waiting for output for `drainLimit` in all, or brought more than
/// can have been buffered at the exit.
public struct LiveProcessRunner: ProcessRunner {
    let drainLimit: Duration

    public init(drainLimit: Duration = .seconds(5)) { self.drainLimit = drainLimit }

    public func run(_ command: ProcessCommand, onLine: @escaping @Sendable (String) -> Void) async throws -> ProcessOutcome {
        try Task.checkCancellation()
        let session = Session(drainLimit: drainLimit)
        let outcome = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                session.start(command, onLine: onLine, continuation: continuation)
            }
        } onCancel: {
            session.cancel()
        }
        if session.wasCancelled { throw CancellationError() }
        return outcome
    }
}

extension LiveProcessRunner {
    /// One child process. State lives behind a `Mutex`, so handlers may fire on any queue.
    fileprivate final class Session: Sendable {
        private struct State {
            var process: Process?
            var readHandle: FileHandle?
            var onLine: (@Sendable (String) -> Void)?
            var continuation: CheckedContinuation<ProcessOutcome, any Error>?
            var buffer = Data()
            var lines: [String] = []
            var exitCode: Int32?
            var reachedEOF = false
            var cancelled = false
            /// Bumped on every chunk after exit, so only the latest idle timer can fire.
            var idleGeneration = 0
            /// True while `onLine` is being called outside the lock; the idle cap must not fire then.
            var delivering = false
            /// Set once the idle cap gave up on the pipe; later chunks are ignored.
            var abandoned = false
            /// After the exit: bytes read, time the pipe sat waiting between deliveries, and when the last one ended.
            var drainedBytes = 0
            var drainWaited = Duration.zero
            var lastDelivered: ContinuousClock.Instant?
            var leftovers: ProcessGroups?
        }

        /// More than a pipe buffers: output read after the exit beyond this comes from a process still running.
        private static let drainByteLimit = 1 << 20
        private let drainLimit: Duration
        private let state = Mutex(State())

        init(drainLimit: Duration) { self.drainLimit = drainLimit }

        var wasCancelled: Bool { state.withLock { $0.cancelled } }

        func start(
            _ command: ProcessCommand, onLine: @escaping @Sendable (String) -> Void,
            continuation: CheckedContinuation<ProcessOutcome, any Error>
        ) {
            let process = Process()
            if command.executable.hasPrefix("/") {
                process.executableURL = URL(fileURLWithPath: command.executable)
                process.arguments = command.arguments
            } else {
                process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                process.arguments = [command.executable] + command.arguments
            }
            process.environment = command.environment
            if let directory = command.currentDirectory {
                process.currentDirectoryURL = URL(fileURLWithPath: directory)
            }
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = command.discardsStandardError ? FileHandle.nullDevice : pipe
            let input = command.standardInput.map { _ in Pipe() }
            process.standardInput = input ?? FileHandle.nullDevice
            let handle = pipe.fileHandleForReading

            state.withLock {
                $0.process = process
                $0.readHandle = handle
                $0.onLine = onLine
                $0.continuation = continuation
                $0.leftovers = command.leftovers
            }
            handle.readabilityHandler = { [self] handle in
                receive(handle.availableData)
            }
            process.terminationHandler = { [self] process in
                terminated(process.terminationStatus)
            }
            do {
                try process.run()
            } catch {
                handle.readabilityHandler = nil
                let continuation = state.withLock { state -> CheckedContinuation<ProcessOutcome, any Error>? in
                    defer { state.continuation = nil; state.onLine = nil }
                    return state.continuation
                }
                continuation?.resume(throwing: error)
                return
            }
            if let input, let text = command.standardInput {
                // Small (a password line), so it fits the pipe's buffer and the write does not wait for the child.
                let writer = input.fileHandleForWriting
                try? writer.write(contentsOf: Data(text.value.utf8))
                try? writer.close()
            }
            // Cancellation may have arrived before the process existed.
            if state.withLock({ $0.cancelled }) { cancel() }
        }

        func cancel() {
            let process = state.withLock { state -> Process? in
                state.cancelled = true
                return state.process
            }
            // The whole group, so what the child started stops too; also once the child has exited and only those
            // keep the pipe open.
            guard let process, process.processIdentifier > 0 else { return }
            let group = process.processIdentifier
            kill(-group, SIGTERM)
            // SIGKILL after a 2 s grace period if SIGTERM was ignored.
            DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(2)) {
                if ProcessGroups.hasProcesses(group) { kill(-group, SIGKILL) }
            }
        }

        /// Runs on the pipe's serial handler queue, so chunks are processed one at a time and in order.
        /// Lines are parsed under the lock but delivered to `onLine` outside it, so a slow consumer never blocks
        /// `cancel()` or the exit handler.
        private func receive(_ data: Data) {
            let batch = state.withLock { state -> (lines: [String], onLine: @Sendable (String) -> Void)? in
                guard state.continuation != nil, !state.abandoned, let onLine = state.onLine else { return nil }
                state.delivering = true
                if state.exitCode != nil, !data.isEmpty {
                    state.drainedBytes += data.count
                    if let last = state.lastDelivered { state.drainWaited += last.duration(to: .now) }
                }
                var lines: [String] = []
                if data.isEmpty {
                    state.readHandle?.readabilityHandler = nil
                    if let tail = takePartialLine(&state) { lines.append(tail) }
                } else {
                    state.buffer.append(data)
                    while let newline = state.buffer.firstIndex(of: 0x0A) {
                        lines.append(String(decoding: state.buffer[state.buffer.startIndex..<newline], as: UTF8.self))
                        state.buffer.removeSubrange(state.buffer.startIndex...newline)
                    }
                }
                state.lines.append(contentsOf: lines)
                return (lines, onLine)
            }
            guard let batch else { return }
            batch.lines.forEach(batch.onLine)
            let rest = state.withLock { state -> Abandoned? in
                state.delivering = false
                if data.isEmpty {
                    state.reachedEOF = true
                    finishIfDone(&state)
                } else if state.exitCode != nil {
                    // A process the child left running keeps writing: the run does not wait for it.
                    if state.drainedBytes > Self.drainByteLimit || state.drainWaited > drainLimit {
                        return abandon(&state)
                    }
                    state.lastDelivered = .now
                    // Measured from the end of delivery, so the cap only counts time the pipe sat idle.
                    armIdleTimer(&state)
                }
                return nil
            }
            if let rest { finish(rest) }
        }

        private func terminated(_ status: Int32) {
            state.withLock { state in
                guard state.continuation != nil else { return }
                state.exitCode = status
                // Processes of its group that outlive it are stopped with the job.
                if let process = state.process, ProcessGroups.hasProcesses(process.processIdentifier) {
                    state.leftovers?.add(process.processIdentifier)
                }
                if !state.delivering { state.lastDelivered = .now }
                finishIfDone(&state)
                if state.continuation != nil { armIdleTimer(&state) }
            }
        }

        /// After the child exits, output is read until EOF. The only exception is a grandchild that inherited the
        /// pipe and keeps it open: if nothing arrives for 1 s while no delivery is running, stop waiting.
        /// Re-armed after every processed chunk.
        private func armIdleTimer(_ current: inout State) {
            current.idleGeneration += 1
            let generation = current.idleGeneration
            DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(1)) { [self] in
                let rest = state.withLock { state -> Abandoned? in
                    guard state.idleGeneration == generation, !state.delivering else { return nil }
                    return abandon(&state)
                }
                if let rest { finish(rest) }
            }
        }

        /// The partial line left when the pipe is given up on, and who gets it.
        private typealias Abandoned = (tail: String?, onLine: @Sendable (String) -> Void)

        /// Stops reading the pipe; later chunks are ignored. Nil when the run has ended already.
        private func abandon(_ state: inout State) -> Abandoned? {
            guard state.continuation != nil, let onLine = state.onLine else { return nil }
            state.abandoned = true
            state.delivering = true
            state.readHandle?.readabilityHandler = nil
            let tail = takePartialLine(&state)
            if let tail { state.lines.append(tail) }
            return (tail, onLine)
        }

        /// Delivers what `abandon` left, outside the lock, then ends the run.
        private func finish(_ rest: Abandoned) {
            if let tail = rest.tail, !tail.isEmpty { rest.onLine(tail) }
            state.withLock { state in
                state.delivering = false
                state.reachedEOF = true
                finishIfDone(&state)
            }
        }

        private func takePartialLine(_ state: inout State) -> String? {
            guard !state.buffer.isEmpty else { return nil }
            defer { state.buffer.removeAll() }
            return String(decoding: state.buffer, as: UTF8.self)
        }

        private func finishIfDone(_ state: inout State) {
            guard state.reachedEOF, let exitCode = state.exitCode, let continuation = state.continuation else { return }
            state.continuation = nil
            state.onLine = nil
            state.readHandle = nil
            continuation.resume(returning: ProcessOutcome(exitCode: exitCode, output: state.lines.joined(separator: "\n")))
        }
    }
}
