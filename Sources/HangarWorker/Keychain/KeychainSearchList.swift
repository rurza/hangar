import Foundation
import HangarCore

/// The user's keychain search list, the only place Xcode and codesign look for a certificate.
///
/// `security` can only replace the whole list, so adding a keychain is a read and a write. The changes take turns: a
/// VM Mac may export two jobs at once, and each would otherwise write the list back without the other's keychain.
///
/// `security` empties the user's file before it writes the new list, and the name of the default keychain is in there
/// too. Stopped in between, it would leave the user with neither. So everything that writes the file runs in a task of
/// its own, which stopping the job does not reach, and is read back: a list that lost entries is written once more.
///
/// `security` can hang, when macOS's keychain service does. A read is stopped after `limit`. A change is not, for the
/// same reason: it is only no longer waited for, and until it ends nobody may read or change the list here, as two
/// changes at once could mix up the file. An entry it leaves behind goes at the worker's next start.
struct KeychainSearchList: Sendable {
    enum Problem: Error, Equatable, CustomStringConvertible {
        case unreadable
        case lostEntries
        /// This command (`security list-keychains`) took longer than `limit`.
        case hung(String)
        /// One that hung is still at it.
        case changing

        /// Names the tool and what it was to do, and nothing else it was given: a password may be in there.
        init(hung command: ProcessCommand) {
            let words = command.arguments.first == "-i" ? command.standardInput?.value : command.arguments.first
            self = .hung("\((command.executable as NSString).lastPathComponent) \((words ?? "").prefix { $0 != " " })")
        }

        var description: String {
            switch self {
            case .unreadable: "the list of this user's keychains could not be read, so it was not changed"
            case .lostEntries: "the list of this user's keychains lost entries when it was changed, so it was put back"
            case .hung(let command): "\(command) did not answer within \(limit.components.seconds) seconds"
            case .changing: "an earlier change of this user's list of keychains has not finished, so it was not changed again"
            }
        }
    }

    /// How long one `security` may take, which answers at once when all is well.
    static let limit = Duration.seconds(30)

    private let runner: any ProcessRunner
    private let clock: any Clock<Duration>
    private let turns: Turns

    init(runner: any ProcessRunner, clock: any Clock<Duration> = ContinuousClock(), turns: Turns = .shared) {
        self.runner = runner
        self.clock = clock
        self.turns = turns
    }

    /// The user's own part of the list. Throws unless every entry was understood: what is missing here would be
    /// dropped when the list is written back.
    func paths() async throws -> [String] {
        guard await !turns.isChanging else { throw Problem.changing }
        // Without its warnings, which would be mistaken for entries.
        let command = ProcessCommand(
            executable: "/usr/bin/security", arguments: ["list-keychains", "-d", "user"], environment: JobKeychain.environment,
            discardsStandardError: true)
        guard let outcome = try await runner.run(command, limit: Self.limit, clock: clock) else {
            throw Problem(hung: command)
        }
        let paths = JobKeychain.paths(in: outcome.output)
        let lines = outcome.output.split(separator: "\n").filter { !$0.allSatisfy(\.isWhitespace) }
        guard outcome.exitCode == 0, !paths.isEmpty, paths.count == lines.count else { throw Problem.unreadable }
        return paths
    }

    /// Creates the keychain file. Here because macOS may put a new keychain on the list by itself.
    func create(_ keychain: JobKeychain) async throws {
        try await turns.take {
            try Task.checkCancellation()
            try await Task { try await keychain.create(runner: Changes(list: self)) }.value
        }
        try Task.checkCancellation()
    }

    /// Puts a keychain last, after all of the user's.
    func append(_ path: String) async throws {
        try await turns.take {
            let before = try await paths().filter { !Self.isSame($0, path) }
            try Task.checkCancellation()
            try await Task {
                var problem: (any Error)?
                do { try await write(before + [path]) } catch let error as Problem {
                    // It may still be at it: nothing to read back.
                    throw error
                } catch { problem = error }
                let now = (try? await paths()) ?? []
                if !Set(before).isSubset(of: now) {
                    try await write(before)
                    throw Problem.lostEntries
                }
                if let problem { throw problem }
            }.value
        }
        try Task.checkCancellation()
    }

    /// Deletes one of Hangar's keychains, also in a cancelled task. `security` takes its entry off the list with it;
    /// one that is still there, as the file was gone already or could not be deleted, is taken off by itself. Returns
    /// what did not work.
    func delete(_ path: String) async -> String? {
        await Task {
            await turns.take {
                var problem: String?
                let others = try? await paths().filter { !Self.isSame($0, path) }
                if FileManager.default.fileExists(atPath: path) {
                    do {
                        let outcome = try await change(["delete-keychain", path])
                        if outcome.exitCode != 0 { problem = "security delete-keychain exited with status \(outcome.exitCode)" }
                    } catch { problem = "\(error)" }
                }
                do { try await settle(others, without: path) } catch { problem = problem ?? "\(error)" }
                return problem
            }
        }.value
    }

    /// Leaves the list without `path` and with all of `others`, which were on it before the change (nil: it could not
    /// be read). Writes it twice at most.
    private func settle(_ others: [String]?, without path: String) async throws {
        for _ in 1...2 {
            var listed: [String] = []
            do { listed = try await paths() } catch { if others == nil { throw error } }
            let kept = listed.filter { !Self.isSame($0, path) }
            if !Set(others ?? []).isSubset(of: kept) {
                try await write(others ?? [])
            } else if kept.count < listed.count {
                try await write(kept)
            } else {
                return
            }
        }
    }

    /// By name, which holds the job's ID: `security` prints /private/var/… for /var/….
    private static func isSame(_ listed: String, _ path: String) -> Bool {
        (listed as NSString).lastPathComponent == (path as NSString).lastPathComponent
    }

    private func write(_ paths: [String]) async throws {
        let outcome = try await change(["list-keychains", "-d", "user", "-s"] + paths)
        guard outcome.exitCode == 0 else { throw JobKeychainError.failed("security list-keychains", exitCode: outcome.exitCode) }
    }

    private func change(_ arguments: [String]) async throws -> ProcessOutcome {
        try await change(ProcessCommand(
            executable: "/usr/bin/security", arguments: arguments, environment: JobKeychain.environment))
    }

    /// Runs a command that writes the user's file: in a task nobody cancels, and to its end even when that is no longer
    /// waited for. To be called in a turn, from a task that is not cancelled either.
    private func change(_ command: ProcessCommand) async throws -> ProcessOutcome {
        guard await !turns.isChanging else { throw Problem.changing }
        await turns.setChanging(true)
        let (answers, answer) = AsyncStream.makeStream(of: Result<ProcessOutcome, any Error>.self)
        Task {
            let result: Result<ProcessOutcome, any Error>
            do { result = .success(try await runner.run(command, onLine: { _ in })) } catch { result = .failure(error) }
            await turns.setChanging(false)
            answer.yield(result)
        }
        let timer = Task {
            try await clock.sleep(for: Self.limit)
            answer.finish()
        }
        defer { timer.cancel() }
        for await result in answers { return try result.get() }
        throw Problem(hung: command)
    }

    /// `change` for `JobKeychain`, which runs its own commands.
    private struct Changes: ProcessRunner {
        let list: KeychainSearchList

        func run(_ command: ProcessCommand, onLine: @escaping @Sendable (String) -> Void) async throws -> ProcessOutcome {
            try await list.change(command)
        }
    }

    /// Runs one body at a time, in the order they came, and knows whether a change that hung is still running.
    actor Turns {
        static let shared = Turns()

        private(set) var isChanging = false
        private var taken = false
        private var waiting: [CheckedContinuation<Void, Never>] = []

        func setChanging(_ changing: Bool) { isChanging = changing }

        func take<Value: Sendable>(_ body: @Sendable () async throws -> Value) async rethrows -> Value {
            if taken { await withCheckedContinuation { waiting.append($0) } }
            taken = true
            defer { if waiting.isEmpty { taken = false } else { waiting.removeFirst().resume() } }
            return try await body()
        }
    }
}
