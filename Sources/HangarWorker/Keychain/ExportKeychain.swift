import Foundation
import HangarCore

/// Hangar's Developer ID certificate on a Mac without its own, for the length of one export (Developer ID design,
/// decisions 5 and 6).
///
/// It is in a keychain of its own: created in the job's directory with a random password that exists only in this
/// process, the key imported so it cannot be taken out (`IdentityImport`), and added after the user's keychains on the
/// search list. The default keychain and the user's entries stay as they are. When the export ends, however it ends,
/// the keychain is deleted; `sweep` does it for a worker that was killed first.
public struct ExportKeychain: Sendable {
    /// The certificate could not be put in place, so nothing was exported.
    struct Failure: Error, Equatable, CustomStringConvertible {
        var reason: String

        var description: String { "could not use Hangar's Developer ID certificate on this Mac: \(reason)" }
    }

    private let directory: String
    /// Only its file and password: it is never made the default or put first, as a VM job's is.
    private let keychain: JobKeychain
    /// For what does not write the user's search list; the rest is up to `list`.
    private let runner: Limited
    private let list: KeychainSearchList
    private let log: @Sendable (String) -> Void

    /// `directory` is `WorkspaceLayout.exportKeychainDirectory`: made for the export, and removed with all in it.
    init(
        jobID: UUID, directory: String, runner: any ProcessRunner, list: KeychainSearchList, clock: any Clock<Duration>,
        password: SensitiveText = RandomPasswordGenerator().generate(), log: @escaping @Sendable (String) -> Void
    ) {
        self.directory = directory
        keychain = JobKeychain(path: directory + "/" + ExportKeychainName.make(jobID: jobID), password: password)
        self.runner = Limited(runner: runner, clock: clock)
        self.list = list
        self.log = log
    }

    /// Runs `body`, which gets the certificate's name, while Xcode can find the certificate. `teamID` is the team the
    /// app is signed for, nil when it is not known.
    func with<Value: Sendable>(
        _ identity: JobSigningIdentity, teamID: String?, _ body: (_ certificate: String) async throws -> Value
    ) async throws -> Value {
        let result: Result<Value, any Error>
        do {
            result = .success(try await body(try await install(identity, teamID: teamID)))
        } catch {
            result = .failure(error)
        }
        // Also when the job was stopped: `delete` runs in a cancelled task too.
        await remove()
        return try result.get()
    }

    private func install(_ identity: JobSigningIdentity, teamID: String?) async throws -> String {
        do {
            try FileManager.default.createDirectory(
                atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try await list.create(keychain)
            try await IdentityImport.run(
                p12: identity.p12, password: identity.password, into: keychain, directory: directory, runner: runner)
            try await list.append(keychain.path)
            return try await certificate(teamID: teamID)
        } catch let error as CancellationError {
            throw error
        } catch {
            throw error as? Failure ?? Failure(reason: "\(error)")
        }
    }

    /// The name of the certificate, once macOS accepts it for signing. Asked after the keychain is on the search list:
    /// that is where macOS finds the certificate that issued it, on a Mac that has none of Apple's.
    /// One of another team is refused here: Xcode would only say that it found none.
    private func certificate(teamID: String?) async throws -> String {
        let outcome = try await runner.run(
            ProcessCommand(
                executable: "/usr/bin/security", arguments: CodeSigningIdentity.findArguments(in: [keychain.path]),
                environment: JobKeychain.environment),
            onLine: { _ in })
        guard outcome.exitCode == 0,
            let found = CodeSigningIdentity.parse(outcome.output)
                .first(where: { SigningIdentityKind.developerID.includes(commonName: $0.name) })
        else {
            throw Failure(reason: "macOS does not accept it for signing. It may be revoked; check it in Settings › Signing")
        }
        if let teamID, !found.isFor(team: teamID) {
            throw Failure(reason: "“\(found.name)” is not for the app's team, \(teamID)")
        }
        return found.name
    }

    /// Stops a command that takes longer than `KeychainSearchList.limit`, as `security` does when macOS's keychain
    /// service hangs: an export on a VM Mac's host has no job timeout. A VM guest imports its identity without it.
    private struct Limited: ProcessRunner {
        let runner: any ProcessRunner
        let clock: any Clock<Duration>

        /// Nobody here reads the lines as they come.
        func run(_ command: ProcessCommand, onLine: @escaping @Sendable (String) -> Void) async throws -> ProcessOutcome {
            guard let outcome = try await runner.run(command, limit: KeychainSearchList.limit, clock: clock) else {
                throw KeychainSearchList.Problem(hung: command)
            }
            return outcome
        }
    }

    private func remove() async {
        if let problem = await list.delete(keychain.path) {
            log("warning: could not remove the export's keychain cleanly: \(problem)")
        }
        do { try FileManager.default.removeItem(atPath: directory) } catch CocoaError.fileNoSuchFile {} catch {
            log("warning: could not delete the export's keychain: \(error)")
        }
    }

    /// Removes the keychains a worker that was killed during an export left on the search list, with their files. Only
    /// Hangar's own, and only those in the job directories of this worker: another one on this Mac may be exporting.
    /// Before the first job, and before the job directories themselves are swept. Returns lines for the worker's log.
    public static func sweep(jobsDirectories: [String], runner: any ProcessRunner) async -> [String] {
        await sweep(jobsDirectories: jobsDirectories, list: KeychainSearchList(runner: runner))
    }

    static func sweep(jobsDirectories: [String], list: KeychainSearchList) async -> [String] {
        let listed: [String]
        do { listed = try await list.paths() } catch { return ["could not look for leftover export keychains: \(error)"] }
        // As given, and as `security` prints them: /private/var/… for /var/….
        let roots = jobsDirectories.flatMap { directory in
            [URL(fileURLWithPath: directory).standardizedFileURL.path] + (realpath(directory, nil).map { resolved in
                defer { free(resolved) }
                return [String(cString: resolved)]
            } ?? [])
        }
        var lines: [String] = []
        for path in listed where ExportKeychainName.matches(path: path) {
            guard roots.contains(where: { path.hasPrefix($0 + "/") }), !path.split(separator: "/").contains("..") else { continue }
            let problem = await list.delete(path)
            // Not left for the sweep of the job directories when `security` could not delete it.
            try? FileManager.default.removeItem(atPath: path)
            let name = (path as NSString).lastPathComponent
            lines.append(problem.map { "could not remove the leftover export keychain \(name): \($0)" }
                ?? "removed the leftover export keychain \(name)")
        }
        return lines
    }
}
