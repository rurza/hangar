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
struct KeychainSearchList: Sendable {
    enum Problem: Error, Equatable, CustomStringConvertible {
        case unreadable
        case lostEntries

        var description: String {
            switch self {
            case .unreadable: "the list of this user's keychains could not be read, so it was not changed"
            case .lostEntries: "the list of this user's keychains lost entries when it was changed, so it was put back"
            }
        }
    }

    private static let turns = Turns()
    private let runner: any ProcessRunner

    init(runner: any ProcessRunner) {
        self.runner = runner
    }

    /// The user's own part of the list. Throws unless every entry was understood: what is missing here would be
    /// dropped when the list is written back.
    func paths() async throws -> [String] {
        let outcome = try await security(["list-keychains", "-d", "user"])
        let paths = JobKeychain.paths(in: outcome.output)
        let lines = outcome.output.split(separator: "\n").filter { !$0.allSatisfy(\.isWhitespace) }
        guard outcome.exitCode == 0, !paths.isEmpty, paths.count == lines.count else { throw Problem.unreadable }
        return paths
    }

    /// Creates the keychain file. Here because macOS may put a new keychain on the list by itself.
    func create(_ keychain: JobKeychain) async throws {
        try await Self.turns.take {
            try Task.checkCancellation()
            try await Task { try await keychain.create(runner: runner) }.value
        }
        try Task.checkCancellation()
    }

    /// Puts a keychain last, after all of the user's.
    func append(_ path: String) async throws {
        try await Self.turns.take {
            let before = try await paths().filter { !Self.isSame($0, path) }
            try Task.checkCancellation()
            try await Task {
                var problem: (any Error)?
                do { try await write(before + [path]) } catch { problem = error }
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
            await Self.turns.take {
                var problem: String?
                let others = try? await paths().filter { !Self.isSame($0, path) }
                if FileManager.default.fileExists(atPath: path) {
                    do {
                        let outcome = try await security(["delete-keychain", path])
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
            let listed = try? await paths()
            let kept = listed?.filter { !Self.isSame($0, path) }
            if let kept, Set(others ?? []).isSubset(of: kept) {
                if kept.count == listed?.count { return }
                try await write(kept)
            } else {
                guard let others else { throw Problem.unreadable }
                try await write(others)
            }
        }
    }

    /// By name, which holds the job's ID: `security` prints /private/var/… for /var/….
    private static func isSame(_ listed: String, _ path: String) -> Bool {
        (listed as NSString).lastPathComponent == (path as NSString).lastPathComponent
    }

    private func write(_ paths: [String]) async throws {
        let outcome = try await security(["list-keychains", "-d", "user", "-s"] + paths)
        guard outcome.exitCode == 0 else { throw JobKeychainError.failed("security list-keychains", exitCode: outcome.exitCode) }
    }

    /// Without its warnings, which would be mistaken for entries.
    private func security(_ arguments: [String]) async throws -> ProcessOutcome {
        try await runner.run(
            ProcessCommand(
                executable: "/usr/bin/security", arguments: arguments, environment: JobKeychain.environment,
                discardsStandardError: true),
            onLine: { _ in })
    }

    /// Runs one body at a time, in the order they came.
    private actor Turns {
        private var taken = false
        private var waiting: [CheckedContinuation<Void, Never>] = []

        func take<Value: Sendable>(_ body: @Sendable () async throws -> Value) async rethrows -> Value {
            if taken { await withCheckedContinuation { waiting.append($0) } }
            taken = true
            defer { if waiting.isEmpty { taken = false } else { waiting.removeFirst().resume() } }
            return try await body()
        }
    }
}
