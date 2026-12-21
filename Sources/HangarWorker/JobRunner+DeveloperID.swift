import Foundation
import HangarCore

/// Which certificate a Developer ID export signs with (Developer ID design, decisions 1 to 4). An App Store Connect
/// key cannot use Apple's cloud-managed one, so there has to be one in a keychain: this Mac's own when it has it, and
/// then the server's never leaves the server; else the server's, for the length of the export.
extension JobRunner {
    /// Runs `export` with a certificate in reach. Without a team key it runs as it is: the Xcode account on this Mac
    /// signs. So does every other export, and a VM guest, which never exports a Developer ID app.
    func withDeveloperID<Value: Sendable>(
        _ assignment: JobAssignment, prepared: Prepared, layout: WorkspaceLayout, log: @escaping @Sendable (String) -> Void,
        _ export: () async throws -> Value
    ) async throws -> Value {
        let action = assignment.job.action
        guard action.export == .developerID, prepared.teamKey != nil, keychain == nil else { return try await export() }
        let team = assignment.workflow.teamID ?? Self.team(ofArchive: layout.archive(scheme: action.scheme))
        if let own = await ownDeveloperID(team: team) {
            log("signing with \(own.name) from this Mac's keychain")
            return try await export()
        }
        log("this Mac has no valid Developer ID certificate\(team.map { " for team \($0)" } ?? ""); asking Hangar for its own")
        switch try await askForDeveloperID(jobID: assignment.job.id, teamID: team, log: log) {
        case .unavailable(let reason):
            throw DeveloperIDProblem(description: reason)
        case .unsupported:
            log("this Hangar server is too old to lend one; exporting without it")
            return try await export()
        case .identity(let identity):
            return try await ExportKeychain(
                jobID: assignment.job.id, directory: layout.exportKeychainDirectory, runner: runner,
                list: KeychainSearchList(runner: runner, clock: clock), clock: clock, log: log
            ).with(identity, teamID: team) { certificate in
                log("signing with Hangar's Developer ID certificate (\(certificate)); it leaves this Mac when the export ends")
                return try await export()
            }
        }
    }

    /// The first valid Developer ID Application identity of `team` (nil: of any) in this Mac's own keychains. None
    /// when `security` does not say in time: Hangar's may still do.
    private func ownDeveloperID(team: String?) async -> CodeSigningIdentity? {
        await CodeSigningIdentity.own { [runner, clock] arguments in
            try? await runner.run(
                ProcessCommand(executable: "/usr/bin/security", arguments: arguments, environment: JobKeychain.environment),
                limit: KeychainSearchList.limit, clock: clock)
        }
        .first { identity in
            SigningIdentityKind.developerID.includes(commonName: identity.name) && identity.isFor(team: team)
        }
    }

    /// The team that signed the archive, which its export signs for when the workflow names none.
    static func team(ofArchive path: String) -> String? {
        let info = FileManager.default.contents(atPath: path + "/Info.plist")
            .flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
        return nonEmpty((info?["ApplicationProperties"] as? [String: Any])?["Team"] as? String)
    }

    /// Asks again while the server cannot be reached, or does not know that this export runs, as long as an upload
    /// does: the app is already built. It lends only to an export that runs, and steps are reported at best effort, so
    /// each time it is told first.
    private func askForDeveloperID(
        jobID: UUID, teamID: String?, log: @escaping @Sendable (String) -> Void
    ) async throws -> DeveloperIDAnswer {
        var delays = Self.uploadRetryDelays[...]
        while true {
            do {
                return try await connection.developerID(jobID: jobID, teamID: teamID)
            } catch {
                try Task.checkCancellation()
                let problem = "could not ask Hangar for its Developer ID certificate: \(ServerConnectionError.brief(error))"
                let isUntold = if case .refused(_, let refusal) = error as? ServerConnectionError {
                    refusal.code == "job_state_conflict"
                } else { false }
                guard isUntold || ServerConnectionError.isTransient(error), let delay = delays.popFirst() else {
                    throw DeveloperIDProblem(description: problem)
                }
                log("\(problem); trying again in \(delay)")
                try await clock.sleep(for: delay)
                try? await connection.step(jobID: jobID, StepUpdate(name: StepName.export, status: .running, at: Date()))
            }
        }
    }
}

/// Why there is no certificate to export with; the step's failure is this sentence.
struct DeveloperIDProblem: Error, Equatable, CustomStringConvertible {
    var description: String
}
