import Foundation
import HangarCore

/// The user's keychain search list, the only place Xcode and codesign look for a certificate.
///
/// `security` can only replace the whole list, so adding a keychain is a read and a write. The changes take turns: a
/// VM Mac may export two jobs at once, and each would otherwise write the list back without the other's keychain.
struct KeychainSearchList: Sendable {
    enum Problem: Error, Equatable, CustomStringConvertible {
        case unreadable

        var description: String { "the list of this user's keychains could not be read, so it was not changed" }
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

    /// Puts a keychain last, after all of the user's.
    func append(_ path: String) async throws {
        try await Self.turns.take { try await write(try await paths() + [path]) }
    }

    /// Deletes one of Hangar's keychains. `security` takes its entry off the list with it; one that is still there,
    /// as the file was gone already or could not be deleted, is taken off by itself. Returns what did not work.
    func delete(_ path: String) async -> String? {
        await Self.turns.take {
            var problem: String?
            if FileManager.default.fileExists(atPath: path) {
                do {
                    let outcome = try await security(["delete-keychain", path])
                    if outcome.exitCode != 0 { problem = "security delete-keychain exited with status \(outcome.exitCode)" }
                } catch { problem = "\(error)" }
            }
            do {
                // By name, which holds the job's ID: `security` prints /private/var/… for /var/….
                let name = (path as NSString).lastPathComponent
                let listed = try await paths()
                let others = listed.filter { ($0 as NSString).lastPathComponent != name }
                if others.count < listed.count { try await write(others) }
            } catch { problem = problem ?? "\(error)" }
            return problem
        }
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
