import Foundation
import HangarCore
import Synchronization
import Testing

@testable import HangarWorker

/// Hangar's Developer ID certificate in a keychain of its own for one export: what the user's keychains look like
/// meanwhile and afterwards.
@Suite(.timeLimit(.minutes(1))) struct ExportKeychainTests {
    private static let identity = JobSigningIdentity(p12: Data("p12".utf8), password: "p12-password")
    private static let users = FakeSecurity.State().searchList

    private struct Fixture {
        let jobID = UUID()
        let jobs = TestScratch.directory("jobs").path
        let security = FakeSecurity()
        let log = LineSink()

        var name: String { "hangar-export-\(jobID.uuidString).keychain-db" }
        var path: String { directory(jobID) + "/" + name }
        /// Whether anything of the certificate is still on disk.
        var isLeftOver: Bool { FileManager.default.fileExists(atPath: directory(jobID)) }

        func directory(_ jobID: UUID) -> String { "\(jobs)/\(jobID.uuidString)/export-keychain" }

        func keychain(_ other: UUID? = nil) -> ExportKeychain {
            let id = other ?? jobID
            return ExportKeychain(
                jobID: id, directory: directory(id), runner: security, password: SensitiveText("keychain-password"),
                log: log.append)
        }
    }

    @Test func theCertificateIsLastOnTheSearchListForTheExportAndThenGone() async throws {
        let fixture = Fixture()
        let during = try await fixture.keychain().with(Self.identity) { certificate in
            #expect(certificate == FakeSecurity.lentName)
            return fixture.security.searchList
        }

        #expect(during == Self.users + [fixture.path])
        #expect(fixture.security.searchList == Self.users)
        #expect(!fixture.isLeftOver)
        // No default-keychain, and no other change of the list.
        let name = fixture.name
        #expect(fixture.security.asked == [
            "create-keychain -p keychain-password \(name)",
            "set-keychain-settings \(name)",
            "import identity-key.pem -k \(name) -t priv -f openssl -x -T codesign",
            "import identity-certificates.pem -k \(name) -t cert -f pemseq",
            "set-key-partition-list -S apple-tool:,apple:,codesign: -s -k keychain-password \(name)",
            "list-keychains -d user",
            "list-keychains -d user -s login.keychain-db work.keychain-db \(name)",
            "list-keychains -d user",
            "find-identity -v -p codesigning \(name)",
            "list-keychains -d user",
            "delete-keychain \(name)",
            "list-keychains -d user",
        ])
        let commandLines = fixture.security.commands.map { ([$0.executable] + $0.arguments).joined(separator: " ") }
        #expect(!commandLines.contains { $0.contains("password") })
        #expect(fixture.log.all.isEmpty)
    }

    private struct ExportFailed: Error {}

    @Test func aFailedExportLeavesNothingBehind() async {
        let fixture = Fixture()
        await #expect(throws: ExportFailed.self) {
            try await fixture.keychain().with(Self.identity) { _ in throw ExportFailed() }
        }
        #expect(fixture.security.searchList == Self.users)
        #expect(!fixture.isLeftOver)
    }

    /// A stopped job's task is cancelled, and a runner starts nothing in a cancelled task: `security` must run anyway.
    @Test func aCancelledExportLeavesNothingBehind() async {
        let fixture = Fixture()
        let (exporting, started) = AsyncStream.makeStream(of: Void.self)
        let task = Task {
            try await fixture.keychain().with(Self.identity) { _ in
                started.finish()
                try await Task.sleep(for: .seconds(3600))
            }
        }
        for await _ in exporting {}
        #expect(fixture.security.searchList.last == fixture.path)
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(fixture.security.searchList == Self.users)
        #expect(!fixture.isLeftOver)
    }

    /// `security` empties the user's list before it writes the new one: a job cancelled in between must not stop it.
    @Test func aJobCancelledWhileTheListIsWrittenKeepsTheUsersKeychains() async {
        let fixture = Fixture()
        let (changing, started) = AsyncStream.makeStream(of: Void.self)
        let (cancelled, goOn) = AsyncStream.makeStream(of: Void.self)
        fixture.security.state.withLock {
            $0.whileChanging = {
                started.finish()
                for await _ in cancelled {}
            }
        }
        let task = Task {
            try await fixture.keychain().with(Self.identity) { _ in Issue.record("exported") }
        }
        for await _ in changing {}
        task.cancel()
        goOn.finish()

        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(fixture.security.searchList == Self.users)
        #expect(!fixture.isLeftOver)
    }

    /// Whatever stops `security` halfway, the user gets their list back: when the certificate is put on it, and when
    /// it is taken off.
    @Test(arguments: ["list-keychains -d user -s", "delete-keychain"])
    func aListThatLostTheUsersKeychainsIsWrittenAgain(change: String) async {
        let fixture = Fixture()
        fixture.security.state.withLock { $0.emptiesList = change }
        let result = try? await fixture.keychain().with(Self.identity) { _ in "exported" }

        #expect(fixture.security.state.withLock { $0.emptiesList } == nil)
        #expect(result == (change == "delete-keychain" ? "exported" : nil))
        #expect(fixture.security.searchList == Self.users)
        #expect(!fixture.isLeftOver)
    }

    @Test func aCertificateMacOSDoesNotAcceptIsNotExportedWith() async {
        let fixture = Fixture()
        fixture.security.state.withLock { $0.lent = nil }
        await #expect(throws: ExportKeychain.Failure.self) {
            try await fixture.keychain().with(Self.identity) { _ in Issue.record("exported") }
        }
        #expect(fixture.security.searchList == Self.users)
        #expect(!fixture.isLeftOver)
    }

    /// Writing the list back without having read it would lose the user's login keychain.
    @Test func aSearchListThatCannotBeReadIsNotReplaced() async {
        let fixture = Fixture()
        fixture.security.state.withLock { $0.listFails = true }
        await #expect(throws: ExportKeychain.Failure(reason: KeychainSearchList.Problem.unreadable.description)) {
            try await fixture.keychain().with(Self.identity) { _ in Issue.record("exported") }
        }
        #expect(!fixture.security.commands.contains { $0.arguments.contains("-s") })
        #expect(!fixture.isLeftOver)
    }

    @Test func aKeychainThatCannotBeDeletedStillLeavesTheSearchList() async throws {
        let fixture = Fixture()
        fixture.security.state.withLock { $0.deleteFails = true }
        try await fixture.keychain().with(Self.identity) { _ in }
        #expect(fixture.security.searchList == Self.users)
        #expect(!fixture.isLeftOver)
        #expect(fixture.log.all == [
            "warning: could not remove the export's keychain cleanly: security delete-keychain exited with status 1"
        ])
    }

    /// A VM Mac with two slots: each export adds its keychain to the list the other one is changing.
    @Test func twoExportsAtOnceKeepEachOthersCertificate() async throws {
        let fixture = Fixture()
        let bothIn = Mutex(0)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for id in [UUID(), UUID()] {
                group.addTask {
                    try await fixture.keychain(id).with(Self.identity) { _ in
                        bothIn.withLock { $0 += 1 }
                        while bothIn.withLock({ $0 }) < 2 { try await Task.sleep(for: .milliseconds(1)) }
                        #expect(Set(fixture.security.searchList).isSuperset(of: Self.users))
                        #expect(fixture.security.searchList.contains { $0.contains(id.uuidString) })
                    }
                }
            }
            try await group.waitForAll()
        }
        #expect(fixture.security.searchList == Self.users)
    }

    /// Killed in the middle of an export: its keychain is still listed, perhaps without its file. Another worker's on
    /// the same Mac, and whatever else the user has there, is not this worker's to delete.
    @Test func aWorkerThatWasKilledRemovesItsLeftoversAtItsNextStart() async throws {
        let fixture = Fixture()
        try FileManager.default.createDirectory(
            atPath: fixture.directory(fixture.jobID), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: fixture.path, contents: Data())
        let gone = "\(fixture.directory(UUID()))/hangar-export-\(UUID().uuidString).keychain-db"
        let others = [
            "/Users/me/other-worker/jobs/J/export-keychain/hangar-export-\(UUID().uuidString).keychain-db",
            fixture.jobs + "/J/mine.keychain-db",
        ]
        fixture.security.state.withLock { $0.searchList = [others[0], fixture.path] + Self.users + [gone, others[1]] }

        let lines = await ExportKeychain.sweep(jobsDirectories: [fixture.jobs], runner: fixture.security)

        #expect(fixture.security.searchList == [others[0]] + Self.users + [others[1]])
        #expect(!FileManager.default.fileExists(atPath: fixture.path))
        #expect(lines.count == 2)

        let before = fixture.security.commands.count
        #expect(await ExportKeychain.sweep(jobsDirectories: [fixture.jobs], runner: fixture.security).isEmpty)
        #expect(fixture.security.asked.dropFirst(before) == ["list-keychains -d user"])
    }
}
