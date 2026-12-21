import Clocks
import Foundation
import HangarCore
import Testing

@testable import HangarWorker

/// Which certificate a Developer ID export signs with, and when the server is asked for its own. Run as a VM Mac's
/// host does after a build; a local build's export is the same step.
@Suite(.timeLimit(.minutes(1))) struct DeveloperIDExportTests {
    private static let lent = JobSigningIdentity(p12: Data("p12".utf8), password: "p12-password")
    private static let users = FakeSecurity.State().searchList
    private static let login = users[0]

    private struct Fixture {
        let root = TestScratch.directory("developer-id").path
        let security = FakeSecurity()
        let connection = FakeServerConnection()
        let clock = TestClock()
        var assignment: JobAssignment

        init(workflowTeam: String? = "TEAM123", archiveTeam: String = "TEAM123") throws {
            let action = WorkflowAction(scheme: "Demo", platform: .macOS, export: .developerID, notarize: false)
            assignment = WorkerLoopTests.assignment()
            assignment.job.action = action
            assignment.workflow.actions = [action]
            assignment.workflow.teamID = workflowTeam
            assignment.appStoreConnectKey = AppStoreConnectKey(keyID: "KEY123", issuerID: "issuer-1", privateKey: "PEM")
            try XcodeLocatorTests.makeXcode(
                in: URL(fileURLWithPath: root + "/apps"), name: "Xcode.app", version: "27.2", build: "27C100")
            let archive = jobRunner.layout(for: assignment).archive(scheme: "Demo")
            try FileManager.default.createDirectory(
                atPath: archive + "/Products/Applications/Demo.app/Contents", withIntermediateDirectories: true)
            try PropertyListSerialization.data(
                fromPropertyList: ["ApplicationProperties": ["Team": archiveTeam]], format: .xml, options: 0
            ).write(to: URL(fileURLWithPath: archive + "/Info.plist"))
        }

        var jobRunner: JobRunner {
            JobRunner(
                connection: connection, runner: security,
                locator: XcodeLocator(runner: RecordingProcessRunner(), applicationsDirectory: root + "/apps"),
                dataDirectory: root, machineName: "Studio", clock: clock)
        }

        func export(cancelled: @escaping @Sendable () -> Bool = { false }) async -> JobResult {
            // For what waits on the clock: the retries and the watch for a cancelled job.
            await clock.ticking { await jobRunner.runHostExport(assignment, guestLogAbridged: false, cancelled: cancelled) }
        }

        var exportCommand: ProcessCommand? { security.commands.first { $0.arguments.contains("-exportArchive") } }
    }

    @Test func aMacWithoutItsOwnBorrowsHangarsForTheExport() async throws {
        let fixture = try Fixture()
        fixture.connection.setDeveloperIDAnswers([.success(.identity(Self.lent))])

        let result = await fixture.export()

        #expect(result.status == .succeeded, "\(result)")
        let atExport = try #require(fixture.security.listAtExport.first)
        #expect(atExport.dropLast() == Self.users[...])
        #expect(atExport.last?.hasPrefix(fixture.root + "/jobs/") == true)
        #expect(fixture.security.searchList == Self.users)
        #expect(fixture.connection.logLines.contains(
            "signing with Hangar's Developer ID certificate (\(FakeSecurity.lentName)); it leaves this Mac when the export ends"))
        #expect(!fixture.connection.logLines.contains { $0.contains("p12-password") })
        // Xcode reads the search list `security` changed: that of the same home.
        #expect(fixture.exportCommand?.environment["HOME"] == JobKeychain.environment["HOME"])
    }

    struct Own: Sendable, CustomTestStringConvertible {
        var testDescription: String
        var workflowTeam: String?
        var archiveTeam = "TEAM123"
        /// The team of the certificate in the Mac's login keychain.
        var team: String
        /// It is another export's, running at the same time, and not in the login keychain.
        var borrowed = false
        /// `security` cannot say which keychains there are.
        var listFails = false
        var isUsed: Bool
        /// The team the server is asked for when it is not.
        var asksFor = "TEAM123"
    }

    /// The server's key does not leave the server when the Mac can sign by itself. What another export has borrowed
    /// goes when that one ends. The server here is older than the question, so whoever has to ask exports as before.
    @Test(arguments: [
        Own(testDescription: "the workflow's team", workflowTeam: "TEAM123", team: "TEAM123", isUsed: true),
        Own(testDescription: "another team", workflowTeam: "TEAM123", team: "OTHER456", isUsed: false),
        Own(testDescription: "the archive's team", archiveTeam: "OTHER456", team: "OTHER456", isUsed: true),
        Own(testDescription: "not the archive's team", archiveTeam: "OTHER456", team: "TEAM123", isUsed: false, asksFor: "OTHER456"),
        Own(testDescription: "another export's", workflowTeam: "TEAM123", team: "TEAM123", borrowed: true, isUsed: false),
        Own(testDescription: "nobody knows whose", workflowTeam: "TEAM123", team: "TEAM123", borrowed: true, listFails: true, isUsed: false),
    ])
    func theMacsOwnCertificateIsUsedInstead(_ own: Own) async throws {
        let fixture = try Fixture(workflowTeam: own.workflowTeam, archiveTeam: own.archiveTeam)
        let name = "Developer ID Application: Acme Ltd (\(own.team))"
        let keychain = own.borrowed ? "/w/jobs/J/export-keychain/hangar-export-J.keychain-db" : Self.login
        fixture.security.state.withLock {
            if own.borrowed { $0.searchList.append(keychain) }
            $0.identities[keychain] = name
            $0.listFails = own.listFails
        }
        let list = fixture.security.searchList

        let result = await fixture.export()

        #expect(result.status == .succeeded, "\(result)")
        #expect(fixture.connection.developerIDRequests == (own.isUsed ? [] : [own.asksFor]))
        #expect(fixture.connection.logLines.contains("signing with \(name) from this Mac's keychain") == own.isUsed)
        #expect(fixture.security.listAtExport == [list])
        #expect(!fixture.security.commands.contains { $0.standardInput != nil })
    }

    /// `security` may hang on one of the user's keychains only, and an export on a VM Mac's host has no job timeout.
    @Test func aMacThatCannotSayWhatItHasInTimeBorrowsHangars() async throws {
        let fixture = try Fixture()
        fixture.connection.setDeveloperIDAnswers([.success(.identity(Self.lent))])
        fixture.security.state.withLock { $0.hangs = "find-identity -v -p codesigning login.keychain-db" }

        let result = await fixture.export()

        #expect(result.status == .succeeded, "\(result)")
        #expect(fixture.connection.developerIDRequests == ["TEAM123"])
        #expect(fixture.security.listAtExport.first?.count == Self.users.count + 1)
    }

    /// What the server answers while it does not know that the export runs.
    private static let notExporting = Result<DeveloperIDAnswer, any Error>.failure(
        ServerConnectionError.refused(409, APIError(code: "job_state_conflict", message: "Job J is not exporting.")))

    /// The last one: a job the server has ended itself never exports, however often it is told.
    @Test(arguments: [
        ([.success(.unavailable("no Developer ID certificate for team TEAM123: import one in Settings › Signing"))],
            "export: no Developer ID certificate for team TEAM123: import one in Settings › Signing"),
        ([.failure(ServerConnectionError.refused(403, APIError(code: "job_token_scope", message: "Not with a job token.")))],
            "export: could not ask Hangar for its Developer ID certificate: the server answered HTTP 403: Not with a job token."),
        (Array(repeating: notExporting, count: 7),
            "export: could not ask Hangar for its Developer ID certificate: the server answered HTTP 409: Job J is not exporting."),
    ] as [([Result<DeveloperIDAnswer, any Error>], String)])
    func withoutACertificateNothingIsExported(answers: [Result<DeveloperIDAnswer, any Error>], reason: String) async throws {
        let fixture = try Fixture()
        fixture.connection.setDeveloperIDAnswers(answers)

        let result = await fixture.export()

        #expect(result == JobResult(status: .failed, failureReason: reason))
        #expect(fixture.exportCommand == nil)
    }

    /// The app is built by now: a server that restarts does not cost it, nor does a lost report that the export runs,
    /// which the server wants to have before it lends the certificate.
    @Test(arguments: [
        [.failure(URLError(.cannotConnectToHost)), .failure(ServerConnectionError.status(503, method: "POST", path: "p"))],
        [notExporting],
    ] as [[Result<DeveloperIDAnswer, any Error>]])
    func theServerIsToldAndAskedAgain(failures: [Result<DeveloperIDAnswer, any Error>]) async throws {
        let fixture = try Fixture()
        fixture.connection.setDeveloperIDAnswers(failures + [.success(.identity(Self.lent))])

        let result = await fixture.export()

        #expect(result.status == .succeeded, "\(result)")
        #expect(fixture.security.listAtExport.first?.count == Self.users.count + 1)
        #expect(fixture.connection.steps.filter { $0.name == "export" }.map(\.status)
            == [.running] + failures.map { _ in .running } + [.succeeded])
    }

    /// Cancelled, stopped with the worker or past its timeout: all of them end the step this way.
    @Test func aStoppedJobReturnsTheCertificate() async throws {
        let fixture = try Fixture()
        fixture.connection.setDeveloperIDAnswers([.success(.identity(Self.lent))])
        fixture.security.recording.scriptHang { $0.arguments.contains("-exportArchive") }

        let result = await fixture.export(cancelled: { [security = fixture.security] in !security.listAtExport.isEmpty })

        #expect(result.status == .cancelled)
        #expect(fixture.security.listAtExport.first?.count == Self.users.count + 1)
        #expect(fixture.security.searchList == Self.users)
        #expect(fixture.security.asked.contains { $0.hasPrefix("delete-keychain ") })
    }

    /// Without a team key the Xcode account on this Mac signs, as it always did.
    @Test func anIndividualKeyExportsWithTheXcodeAccount() async throws {
        var fixture = try Fixture()
        fixture.assignment.appStoreConnectKey?.issuerID = nil
        #expect(await fixture.export().status == .succeeded)
        #expect(fixture.connection.developerIDRequests.isEmpty)
        #expect(fixture.security.asked.isEmpty)
    }
}
