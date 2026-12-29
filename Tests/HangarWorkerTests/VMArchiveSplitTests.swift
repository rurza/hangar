import Foundation
import HangarCore
import Logging
import Synchronization
import Testing

@testable import HangarWorker

/// Every message logged through a `RecordingLogHandler`, for tests that check what a job logged.
final class LogRecord: Sendable {
    let messages = Mutex<[(level: Logger.Level, message: String)]>([])

    var logger: Logger { Logger(label: "test") { _ in RecordingLogHandler(record: self) } }
}

struct RecordingLogHandler: LogHandler {
    let record: LogRecord
    var metadata: Logger.Metadata = [:]
    var logLevel: Logger.Level = .trace

    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    func log(event: LogEvent) {
        record.messages.withLock { $0.append((event.level, event.message.description)) }
    }
}

/// Leaves what `tar` would when the host copies a path out of the VM (`GuestSSH.fetch`), and an `.ipa` for an export.
final class FetchingRunner: ProcessRunner {
    let recording = RecordingProcessRunner()
    /// A link to put into the copied archive, to check that the host refuses it.
    let planted = Mutex<String?>(nil)
    /// Runs as each copy starts, with its number (from 1): a test makes one take long.
    let onCopy = Mutex<(@Sendable (Int) async throws -> Void)?>(nil)
    private let copies = Mutex(0)

    static func isCopy(_ command: ProcessCommand) -> Bool {
        command.executable == "/bin/bash" && command.arguments.last?.contains("/usr/bin/tar -xf -") == true
    }

    var commands: [ProcessCommand] { recording.commands }

    func run(_ command: ProcessCommand, onLine: @escaping @Sendable (String) -> Void) async throws -> ProcessOutcome {
        let outcome = try await recording.run(command, onLine: onLine)
        if Self.isCopy(command), let onCopy = onCopy.withLock({ $0 }) {
            try await onCopy(copies.withLock { $0 += 1; return $0 })
        }
        let fileManager = FileManager.default
        if Self.isCopy(command), let script = command.arguments.last,
            let staging = script.components(separatedBy: " -C ").last?.components(separatedBy: ";").first,
            let name = script.components(separatedBy: " -cf - ").last?.components(separatedBy: "'").first
        {
            let root = staging + "/" + name
            switch (name as NSString).pathExtension {
            case "xcarchive":
                try fileManager.createDirectory(atPath: root + "/Products/Applications/Demo.app", withIntermediateDirectories: true)
                try fileManager.createDirectory(atPath: root + "/dSYMs", withIntermediateDirectories: true)
                if let target = planted.withLock({ $0 }) {
                    try fileManager.createSymbolicLink(atPath: root + "/Products/Applications/Demo.app/token", withDestinationPath: target)
                }
            case "xcresult": try fileManager.createDirectory(atPath: root, withIntermediateDirectories: true)
            case "txt": try "guest line\n".write(toFile: root, atomically: true, encoding: .utf8)
            default:
                try fileManager.createDirectory(atPath: root, withIntermediateDirectories: true)
                try "notes".write(toFile: root + "/WhatToTest.en-US.txt", atomically: true, encoding: .utf8)
            }
        }
        if command.arguments.contains("-exportArchive"), let index = command.arguments.firstIndex(of: "-exportPath") {
            fileManager.createFile(atPath: command.arguments[index + 1] + "/Demo.ipa", contents: Data("ipa".utf8))
        }
        return outcome
    }
}

@Suite(.timeLimit(.minutes(1))) struct VMArchiveSplitTests {
    static let handOff = ArchiveHandOff(
        archivePath: "/Volumes/workspace/hangar/jobs/demo/J/Demo.xcarchive",
        resultBundlePath: "/Volumes/workspace/hangar/jobs/demo/J/Demo.xcresult",
        testFlightDirectory: "/Volumes/workspace/hangar/jobs/demo/J/repo/TestFlight",
        fullLogPath: "/Volumes/workspace/hangar/jobs/demo/J/full-log.txt", fullLogAbridged: true)

    struct Setup {
        let fixture: VMFixture
        let engine = FakeEngine()
        let runner = FetchingRunner()
        let connection = FakeTokenConnection()
        let launcher: FakeSessionLauncher
        let applications = NSTemporaryDirectory() + "hangar-vm-apps-" + UUID().uuidString

        init(
            hostXcode: String? = "27.2",
            script: @escaping @Sendable (FakeGuestSession, String) -> Void = VMArchiveSplitTests.handingOff
        ) throws {
            fixture = try VMFixture()
            try fixture.saveSlot(0)
            launcher = FakeSessionLauncher(script: script)
            if let hostXcode { try install(hostXcode) }
        }

        func install(_ version: String) throws {
            try XcodeLocatorTests.makeXcode(
                in: URL(fileURLWithPath: applications), name: "Xcode.app", version: version, build: "27C100")
        }

        func jobRunner(clock: any Clock<Duration> = ContinuousClock()) -> VMJobRunner {
            var launcherConfig = VMLauncher(host: fixture.host(engine, runner: runner))
            launcherConfig.host.clock = clock
            launcherConfig.pollInterval = .milliseconds(10)
            var jobRunner = VMJobRunner(
                launcher: launcherConfig, connection: connection, serverURL: URL(string: "http://mini:8787")!,
                identity: VMIdentityStore(dataDirectory: fixture.root), slots: VMSlotPool(count: 1),
                workerBinary: "/usr/local/bin/hangar-worker", sessions: launcher, cancelGrace: .seconds(5))
            jobRunner.hostLocator = XcodeLocator(runner: RecordingProcessRunner(), applicationsDirectory: applications)
            return jobRunner
        }

        func cleanUp() {
            fixture.cleanUp()
            try? FileManager.default.removeItem(atPath: applications)
        }
    }

    static let request = GuestProvisioningRequest(platform: .iOS, bundleIDs: ["com.acme.demo"])

    /// The guest asks for its development profiles once it has the bundle, then hands off when the answer comes, as
    /// `run-job` does for an archive that got through post-xcodebuild.
    static func handingOff(_ session: FakeGuestSession, _ line: String) {
        if line.hasPrefix("{") {
            session.print(GuestJobRunner.provisioningLine(request))
        } else if line.hasPrefix("provisioning ") {
            session.print(GuestJobRunner.outcomeLine(.handOff(handOff)))
            session.end(0)
        }
    }

    /// The lines the host sent after the bundle that answer a provisioning request.
    static func replies(_ setup: Setup) -> [String] {
        (setup.launcher.sessions.first?.sent ?? []).filter { $0.hasPrefix("provisioning") }
    }

    static func archive() -> JobAssignment {
        var assignment = WorkerLoopTests.assignment()
        assignment.appStoreConnectKey = VMJobRunnerTests.key
        assignment.signingIdentity = JobSigningIdentity(p12: Data("p12".utf8), password: "pw")
        assignment.environment = [EnvEntry(name: "SENTRY_AUTH_TOKEN", value: "sentry-secret", isSecret: true)]
        return assignment
    }

    @Test func aHandedOffArchiveIsCopiedOutOfTheVMAndExportedOnTheHost() async throws {
        let setup = try Setup()
        defer { setup.cleanUp() }
        let assignment = Self.archive()
        let result = await setup.jobRunner().run(assignment, cancelled: { false }, stopReason: { nil })

        #expect(result.status == .succeeded, "\(result)")
        // The host reported the export's steps and the result with its own connection.
        let base = setup.connection.base
        #expect(base.result == result)
        #expect(base.finalStatuses.map(\.name) == ["export", "upload-artifacts", "cleanup"])
        #expect(base.uploads.contains("Demo.ipa") && base.uploads.contains("Demo-dSYMs.zip") && base.uploads.contains("full-log.txt"))
        // Copied out with tar over SSH, then the VM stopped before anything exported.
        let commands = setup.runner.commands
        let fetches = commands.filter(FetchingRunner.isCopy)
        #expect(fetches.count == 4)
        let export = try #require(commands.firstIndex { $0.arguments.contains("-exportArchive") })
        #expect(commands[export].arguments.contains("-authenticationKeyID"))
        #expect(!commands[export].environment.values.contains("sentry-secret"))
        #expect(setup.engine.machines.first?.calls.last == .stop)
        // The guest never saw the key.
        let bundleLine = try #require(setup.launcher.sessions.first?.sent.first)
        #expect(!bundleLine.contains("ADMIN"))
        #expect(try JSONCoding.decoder.decode(GuestJobBundle.self, from: Data(bundleLine.utf8)).assignment.appStoreConnectKey == nil)
        #expect(setup.connection.revoked == [assignment.job.id])
        #expect((try? FileManager.default.contentsOfDirectory(atPath: setup.fixture.storage.jobs)) ?? [] == [])
    }

    /// The App Store replaces the Mac's Xcode in place while the image keeps the workflow's.
    @Test func aNewerXcodeOnTheHostExportsTheImagesArchive() async throws {
        let setup = try Setup(hostXcode: "27.10")
        defer { setup.cleanUp() }
        let result = await setup.jobRunner().run(Self.archive(), cancelled: { false }, stopReason: { nil })
        #expect(result.status == .succeeded, "\(result)")
        let export = try #require(setup.runner.commands.first { $0.arguments.contains("-exportArchive") })
        #expect(export.environment["DEVELOPER_DIR"] == setup.applications + "/Xcode.app/Contents/Developer")
    }

    /// The App Store swaps the only Xcode just as the archive is ready: it comes back while the export waits.
    @Test func anExportWaitsForAnXcodeBeingReplaced() async throws {
        let setup = try Setup(hostXcode: nil)
        defer { setup.cleanUp() }
        let clock = InstallingClock { try? setup.install("27.3") }
        let result = await setup.jobRunner(clock: clock).run(Self.archive(), cancelled: { false }, stopReason: { nil })
        #expect(result.status == .succeeded, "\(result)")
    }

    /// The archive's wait can take ten minutes; whoever cancels the build does not wait them out.
    @Test func aCancelEndsTheExportsWaitForXcode() async throws {
        let setup = try Setup()
        defer { setup.cleanUp() }
        let asked = Mutex(false)
        let asking: @Sendable () -> Bool = { asked.withLock { $0 } }
        var jobRunner = setup.jobRunner()
        jobRunner.xcodeProblem = { _ in
            asked.withLock { $0 = true }
            return XcodeProblem(state: XcodeProblem.preparing, detail: "is being prepared")
        }
        let result = await jobRunner.run(Self.archive(), cancelled: asking, stopReason: { nil })
        #expect(result.status == .cancelled, "\(result)")
        #expect(!setup.runner.commands.contains { $0.arguments.contains("-exportArchive") })
    }

    /// Runs `onLongSleep` instead of sleeping for half a minute.
    private struct InstallingClock: Clock {
        var onLongSleep: @Sendable () -> Void
        var now: ContinuousClock.Instant { ContinuousClock.now }
        var minimumResolution: Duration { .zero }
        func sleep(until deadline: ContinuousClock.Instant, tolerance: Duration?) async throws {
            if ContinuousClock.now.duration(to: deadline) > .seconds(20) { return onLongSleep() }
            try await ContinuousClock().sleep(until: deadline)
        }
    }

    @Test func anOlderXcodeOnTheHostDoesNotExport() async throws {
        let setup = try Setup(hostXcode: "27.1")
        defer { setup.cleanUp() }
        let result = await setup.jobRunner().run(Self.archive(), cancelled: { false }, stopReason: { nil })
        #expect(result.failureReason == "Xcode 27.2 not installed")
        #expect(!setup.runner.commands.contains { $0.arguments.contains("-exportArchive") })
    }

    @Test func anArchiveWithALinkOutOfItIsNotExported() async throws {
        let setup = try Setup()
        defer { setup.cleanUp() }
        setup.runner.planted.withLock { $0 = "/Users/hangar/.hangar/machine-token" }
        let result = await setup.jobRunner().run(Self.archive(), cancelled: { false }, stopReason: { nil })
        #expect(result.status == .failed)
        #expect(result.failureReason?.contains("is a link to /Users/hangar/.hangar/machine-token, outside it") == true)
        #expect(!setup.runner.commands.contains { $0.arguments.contains("-exportArchive") })
        #expect(setup.connection.base.result == result)
    }

    // MARK: Lost connections during the copy

    /// A look for `path`'s item in the guest.
    static func isLook(_ command: ProcessCommand, for suffix: String) -> Bool {
        command.executable == "/usr/bin/ssh" && command.arguments.last?.hasPrefix("test -e ") == true
            && command.arguments.last?.hasSuffix(suffix) == true
    }

    /// The archive is finished by now: one lost connection, whichever of the copy's eight it is, must not lose it. An
    /// item that could not be looked for is not one the guest does not have.
    @Test func aConnectionLostWhileTheArchiveIsCopiedOutIsMadeAgain() async throws {
        let setup = try Setup()
        defer { setup.cleanUp() }
        let lost = Mutex<Set<String>>([])
        setup.runner.recording.script({ command in
            let kind: String? =
                if Self.isLook(command, for: ".xcarchive") { "look for the archive" }
                else if Self.isLook(command, for: ".txt") { "look for the log" }
                else if FetchingRunner.isCopy(command), command.arguments[1].contains("Demo.xcarchive") { "copy of the archive" }
                else { nil }
            guard let kind else { return false }
            return lost.withLock { $0.insert(kind).inserted }
        }, lines: [VMJobRunnerTests.bannerTimeout], exitCode: 255)
        let result = await setup.jobRunner(clock: SteppedClock { _ in }).run(
            Self.archive(), cancelled: { false }, stopReason: { nil })

        #expect(result.status == .succeeded, "\(result)")
        #expect(lost.withLock { $0.count } == 3)
        #expect(setup.connection.base.uploads.contains("Demo.ipa") && setup.connection.base.uploads.contains("full-log.txt"))
        // Each try unpacks into a staging directory of its own.
        let copies = setup.runner.commands.filter(FetchingRunner.isCopy).compactMap { $0.arguments.last }
        #expect(copies.count == 5 && Set(copies).count == 5)
    }

    /// Only the time the VM was out of reach counts, not that of the long copy that then went through.
    @Test func aLongCopyAfterALostConnectionLeavesTheOtherItemsTheirTries() async throws {
        let setup = try Setup()
        defer { setup.cleanUp() }
        let clock = SteppedClock { _ in }
        setup.runner.onCopy.withLock { $0 = { copy in if copy == 2 { try await clock.sleep(for: .seconds(600)) } } }
        let lost = Mutex((archive: false, log: false))
        setup.runner.recording.script({ command in
            lost.withLock { lost in
                if FetchingRunner.isCopy(command), !lost.archive { lost.archive = true; return true }
                if Self.isLook(command, for: ".txt"), !lost.log { lost.log = true; return true }
                return false
            }
        }, lines: [], exitCode: 255)
        let result = await setup.jobRunner(clock: clock).run(Self.archive(), cancelled: { false }, stopReason: { nil })
        #expect(result.status == .succeeded, "\(result)")
    }

    @Test func anArchiveThatStaysOutOfReachFailsTheJobAfterABoundedTime() async throws {
        let setup = try Setup()
        defer { setup.cleanUp() }
        setup.runner.recording.script(FetchingRunner.isCopy, lines: [VMJobRunnerTests.bannerTimeout], exitCode: 255)
        let result = await setup.jobRunner(clock: SteppedClock { _ in }).run(
            Self.archive(), cancelled: { false }, stopReason: { nil })
        #expect(result.failureReason == "could not copy the archive out of the build VM on test-mac: copy Demo.xcarchive out of the VM: "
            + "ssh could not reach the VM or the command was killed: \(VMJobRunnerTests.bannerTimeout) (tried again for 90 s)")
        #expect(!setup.runner.commands.contains { $0.arguments.contains("-exportArchive") })
    }

    /// The guest's tar ran and said no: asking again would only hide why.
    @Test func aCopyThatFailsInTheGuestIsFinalAtOnce() async throws {
        let setup = try Setup()
        defer { setup.cleanUp() }
        setup.runner.recording.script(FetchingRunner.isCopy, lines: ["tar: Permission denied"], exitCode: 1)
        let result = await setup.jobRunner(clock: SteppedClock { _ in }).run(
            Self.archive(), cancelled: { false }, stopReason: { nil })
        #expect(result.failureReason == "could not copy the archive out of the build VM on test-mac: copy Demo.xcarchive out of the VM: "
            + "exited with status 1: tar: Permission denied")
        #expect(setup.runner.commands.filter(FetchingRunner.isCopy).count == 1)
    }

    @Test func aJobCancelledWhileItsArchiveIsOutOfReachEndsAsCancelled() async throws {
        let setup = try Setup()
        defer { setup.cleanUp() }
        let copies = Mutex(0)
        setup.runner.recording.script({ command in
            guard FetchingRunner.isCopy(command) else { return false }
            copies.withLock { $0 += 1 }
            return true
        }, lines: [], exitCode: 255)
        let result = await setup.jobRunner(clock: SteppedClock { _ in }).run(
            Self.archive(), cancelled: { copies.withLock { $0 } >= 2 }, stopReason: { "stopped" })
        #expect(result == JobResult(status: .cancelled, failureReason: "stopped"))
        // No connection is made after the cancel.
        #expect(copies.withLock { $0 } == 2)
        #expect(setup.engine.machines.first?.calls.last == .stop)
    }

    /// A big archive takes minutes, all the more when it starts again: a cancel does not wait for it.
    @Test func aCancelStopsACopyThatIsRunning() async throws {
        let setup = try Setup()
        defer { setup.cleanUp() }
        setup.runner.recording.scriptHang(FetchingRunner.isCopy)
        var jobRunner = setup.jobRunner()
        jobRunner.copyCancelPoll = .milliseconds(5)
        let runner = setup.runner
        let result = await jobRunner.run(
            Self.archive(), cancelled: { runner.commands.contains(where: FetchingRunner.isCopy) }, stopReason: { "stopped" })
        #expect(result == JobResult(status: .cancelled, failureReason: "stopped"))
        #expect(setup.engine.machines.first?.calls.last == .stop)
    }

    @Test func handedOffPathsThatAreNotAnArchivesAreRefused() async throws {
        let setup = try Setup { session, line in
            guard line.hasPrefix("{") else { return }
            var handOff = VMArchiveSplitTests.handOff
            handOff.archivePath = "/"
            session.print(GuestJobRunner.outcomeLine(.handOff(handOff)))
            session.end(0)
        }
        defer { setup.cleanUp() }
        let result = await setup.jobRunner().run(Self.archive(), cancelled: { false }, stopReason: { nil })
        #expect(result.failureReason == "the build VM handed off paths that are not an archive's")
        #expect(!setup.runner.commands.contains { $0.arguments.last?.contains("tar -xf -") == true })
    }

    @Test func theHostRelaysTheGuestsListAndAnswersOnItsStandardInput() async throws {
        let setup = try Setup()
        defer { setup.cleanUp() }
        let result = await setup.jobRunner().run(Self.archive(), cancelled: { false }, stopReason: { nil })

        #expect(result.status == .succeeded, "\(result)")
        #expect(setup.connection.provisioningRequests == [
            JobProvisioningRequest(useServerIdentity: true, bundleIDs: ["com.acme.demo"]),
        ])
        let sent = try #require(setup.launcher.sessions.first?.sent)
        let bundleLine = try #require(sent.first)
        #expect(!bundleLine.contains("\"signing\""))
        #expect(!bundleLine.contains("ADMIN"))
        let reply = try #require(Self.replies(setup).first)
        #expect(reply.hasPrefix("provisioning "))
        let answer = try setup.connection.provisioningAnswer.withLock { try $0.get() }
        #expect(GuestControl(line: reply) == .provisioning(answer))
    }

    @Test func aWorkersOwnIdentityAsksWithoutTheServers() async throws {
        let setup = try Setup()
        defer { setup.cleanUp() }
        try VMIdentityStore(dataDirectory: setup.fixture.root).save(p12: Data("own".utf8), password: SensitiveText("pw"))
        _ = await setup.jobRunner().run(Self.archive(), cancelled: { false }, stopReason: { nil })
        #expect(setup.connection.provisioningRequests == [
            JobProvisioningRequest(useServerIdentity: false, bundleIDs: ["com.acme.demo"]),
        ])
    }

    @Test func theDevelopmentKeyReachesTheGuestOnlyInTheReply() async throws {
        let setup = try Setup()
        defer { setup.cleanUp() }
        let key = AppStoreConnectKey(keyID: "DEV1", issuerID: "issuer", privateKey: "DEVPEM")
        setup.connection.provisioningAnswer.withLock {
            $0 = .success(JobProvisioning(missing: [MissingProfile(bundleID: "com.acme.demo", reason: "r")], developmentKey: key))
        }
        _ = await setup.jobRunner().run(Self.archive(), cancelled: { false }, stopReason: { nil })
        let bundleLine = try #require(setup.launcher.sessions.first?.sent.first)
        #expect(!bundleLine.contains("DEV1") && !bundleLine.contains("DEVPEM"))
        let reply = try #require(Self.replies(setup).first)
        #expect(reply.contains("DEV1") && reply.contains("DEVPEM"))
    }

    @Test func aSecondRequestIsIgnored() async throws {
        let setup = try Setup { session, line in
            if line.hasPrefix("{") {
                session.print(GuestJobRunner.provisioningLine(VMArchiveSplitTests.request))
                session.print(GuestJobRunner.provisioningLine(VMArchiveSplitTests.request))
            } else if line.hasPrefix("provisioning ") {
                session.print(GuestJobRunner.outcomeLine(.handOff(VMArchiveSplitTests.handOff)))
                session.end(0)
            }
        }
        defer { setup.cleanUp() }
        let log = LogRecord()
        var jobRunner = setup.jobRunner()
        jobRunner.logger = log.logger
        let result = await jobRunner.run(Self.archive(), cancelled: { false }, stopReason: { nil })
        #expect(result.status == .succeeded, "\(result)")
        #expect(setup.connection.provisioningRequests.count == 1)
        #expect(Self.replies(setup).count == 1)
        let warnings = log.messages.withLock { $0 }.filter { $0.level == .warning }.map(\.message)
        #expect(warnings.contains("ignored a second request for development profiles from the build VM"))
    }

    @Test func aRequestAfterTheSessionEndedIsNotCalledASecondRequest() {
        let log = LogRecord()
        let connection = FakeTokenConnection()
        let relay = GuestProvisioningRelay(
            jobID: UUID(), isArchive: true, useServerIdentity: true, connection: connection,
            logger: log.logger)
        relay.cancel()
        relay.handle(Self.request)
        #expect(log.messages.withLock { $0 }.isEmpty)
        #expect(connection.provisioningRequests.isEmpty)
    }

    @Test func aServerErrorIsSentBackAsAFailure() async throws {
        let setup = try Setup { session, line in
            if line.hasPrefix("{") {
                session.print(GuestJobRunner.provisioningLine(VMArchiveSplitTests.request))
            } else if line.hasPrefix("provisioning-failed ") {
                session.print(GuestJobRunner.resultLine(JobResult(status: .failed, failureReason: String(line.dropFirst(20)))))
                session.end(0)
            }
        }
        defer { setup.cleanUp() }
        setup.connection.provisioningAnswer.withLock { $0 = .failure(.status(503, method: "POST", path: "/api/v1/worker/jobs/x/provisioning")) }
        let result = await setup.jobRunner().run(Self.archive(), cancelled: { false }, stopReason: { nil })
        let reply = try #require(Self.replies(setup).first)
        #expect(reply.hasPrefix("provisioning-failed could not ask Hangar for this archive's development profiles:"))
        #expect(result.status == .failed)
    }

    @Test func onlyAnArchiveGetsDevelopmentProfiles() async throws {
        let setup = try Setup { session, line in
            if line.hasPrefix("{") {
                session.print(GuestJobRunner.provisioningLine(VMArchiveSplitTests.request))
            } else if line.hasPrefix("provisioning") {
                session.print(GuestJobRunner.resultLine(JobResult(status: .failed, failureReason: line)))
                session.end(0)
            }
        }
        defer { setup.cleanUp() }
        var assignment = Self.archive()
        assignment.job.action.kind = .test
        _ = await setup.jobRunner().run(assignment, cancelled: { false }, stopReason: { nil })
        #expect(Self.replies(setup) == ["provisioning-failed only an archive gets development profiles"])
        #expect(setup.connection.provisioningRequests.isEmpty)
    }

    @Test func nothingIsAskedBeforeTheVMBoots() async throws {
        let setup = try Setup { session, line in
            guard line.hasPrefix("{") else { return }
            session.print(GuestJobRunner.resultLine(JobResult(status: .succeeded)))
            session.end(0)
        }
        defer { setup.cleanUp() }
        let result = await setup.jobRunner().run(Self.archive(), cancelled: { false }, stopReason: { nil })
        #expect(result.status == .succeeded)
        #expect(setup.connection.provisioningRequests.isEmpty)
    }

    /// The host no longer fails an iOS archive before boot: the guest gets the answer and fails its archive step with
    /// `GuestSigning.problem`'s reason, which becomes the job's.
    @Test func aMissingIOSProfileWithoutAKeyFailsInTheGuestWithItsReason() async throws {
        let answer = JobProvisioning(missing: [MissingProfile(bundleID: "com.acme.demo", reason: "the bundle ID is not registered for this team")])
        let setup = try Setup { session, line in
            if line.hasPrefix("{") {
                session.print(GuestJobRunner.provisioningLine(VMArchiveSplitTests.request))
            } else if case .provisioning(let received)? = GuestControl(line: line),
                let problem = JobRunner.GuestSigning.problem(received, platform: .iOS)
            {
                session.print(GuestJobRunner.resultLine(JobResult(status: .failed, failureReason: problem)))
                session.end(0)
            }
        }
        defer { setup.cleanUp() }
        setup.connection.provisioningAnswer.withLock { $0 = .success(answer) }
        let result = await setup.jobRunner().run(Self.archive(), cancelled: { false }, stopReason: { nil })
        #expect(!setup.engine.machines.isEmpty)
        #expect(result.status == .failed)
        #expect(result.failureReason == JobRunner.GuestSigning.problem(answer, platform: .iOS))
        #expect(result.failureReason?.contains("com.acme.demo: the bundle ID is not registered for this team") == true)
    }
}

@Suite struct GuestSigningProblemTests {
    static let missing = [MissingProfile(bundleID: "Demo", reason: "App Store Connect could not be asked: timed out")]
    static let key = AppStoreConnectKey(keyID: "DEV1", issuerID: "issuer", privateKey: "DEVPEM")

    /// A Mac archive signs without profiles, unless App Store Connect did not answer: then it fails before Xcode
    /// (build 400000000105 of NepTunes failed three minutes later on every App Group target instead).
    @Test(arguments: [
        (platform: Platform.macOS, unreachable: true, key: nil as AppStoreConnectKey?, fails: true),
        (platform: .macOS, unreachable: true, key: key, fails: false),
        (platform: .macOS, unreachable: false, key: nil, fails: false),
        (platform: .iOS, unreachable: false, key: nil, fails: true),
    ])
    func whenAnArchiveCannotSign(platform: Platform, unreachable: Bool, key: AppStoreConnectKey?, fails: Bool) {
        let provisioning = JobProvisioning(missing: Self.missing, developmentKey: key, appStoreConnectUnreachable: unreachable)
        #expect((JobRunner.GuestSigning.problem(provisioning, platform: platform) != nil) == fails)
    }

    /// A 401 is App Store Connect's answer: the reason names the key, not a silence that another build would cure.
    @Test func aRefusedKeyFailsAMacArchiveWithTheTrueReason() throws {
        let provisioning = JobProvisioning(missing: Self.missing, appStoreConnectUnreachable: true, appStoreConnectRefusedKey: true)
        let problem = try #require(JobRunner.GuestSigning.problem(provisioning, platform: .macOS))
        #expect(problem.contains("refused Hangar's key (HTTP 401), even after it was asked again"))
        #expect(problem.contains("Settings › App Store Connect"))
        #expect(!problem.contains("did not answer"))
    }
}

@Suite(.timeLimit(.minutes(1))) struct GuestCopyTests {
    static func root() throws -> String {
        let root = NSTemporaryDirectory() + "hangar-copy-" + UUID().uuidString + "/Demo.xcarchive"
        try FileManager.default.createDirectory(atPath: root + "/Products/Applications/Demo.app/Frameworks/K.framework/Versions/A", withIntermediateDirectories: true)
        return root
    }

    /// Runs `fetch`'s commands for real, with `ssh` replaced by a script.
    private struct StubbedSSH: ProcessRunner {
        let stub: String
        func run(_ command: ProcessCommand, onLine: @escaping @Sendable (String) -> Void) async throws -> ProcessOutcome {
            var command = command
            command.executable = command.executable == "/usr/bin/ssh" ? stub : command.executable
            command.arguments = command.arguments.map { $0.replacingOccurrences(of: "/usr/bin/ssh", with: stub) }
            return try await LiveProcessRunner().run(command, onLine: onLine)
        }
    }

    /// A connection that breaks in the middle of a file makes the local tar fail as well, with its own status; one
    /// that breaks between two files leaves tar content. Neither may hide the lost connection, or pass as a copy.
    @Test(arguments: [512, 300_000])
    func aCopyThatBreaksMidwayIsALostConnectionAndLeavesNothing(bytes: Int) async throws {
        let guest = try Self.root()
        let folder = (guest as NSString).deletingLastPathComponent
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try Data(repeating: 7, count: 1_000_000).write(to: URL(fileURLWithPath: guest + "/Products/Applications/Demo.app/Demo"))
        let stub = folder + "/ssh"
        try """
            #!/bin/bash
            case "${@: -1}" in test*) exit 0;; esac
            /bin/bash -c "${@: -1}" | /usr/bin/head -c \(bytes)
            exit 255
            """.write(toFile: stub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stub)
        let ssh = GuestSSH(runner: StubbedSSH(stub: stub), privateKey: "/k", hostKeys: .pinned(knownHosts: "/kh"))
        let host = folder + "/host"
        let error = await #expect(throws: GuestCommandError.self) {
            _ = try await ssh.fetch(user: "builder", host: "vm", remotePath: guest, to: host + "/Demo.xcarchive")
        }
        #expect(error?.exitCode == 255)
        #expect(try FileManager.default.contentsOfDirectory(atPath: host) == [])
    }

    @Test func linksInsideTheCopyAreFine() throws {
        let root = try Self.root()
        defer { try? FileManager.default.removeItem(atPath: (root as NSString).deletingLastPathComponent) }
        let framework = root + "/Products/Applications/Demo.app/Frameworks/K.framework"
        try FileManager.default.createSymbolicLink(atPath: framework + "/Versions/Current", withDestinationPath: "A")
        try FileManager.default.createSymbolicLink(atPath: framework + "/K", withDestinationPath: "Versions/Current/K")
        try GuestCopy.check(root)
    }

    @Test(arguments: ["/etc/passwd", "../../../../outside", "../../../../../Demo.xcarchive-sibling"])
    func linksThatLeaveTheCopyAreRefused(target: String) throws {
        let root = try Self.root()
        defer { try? FileManager.default.removeItem(atPath: (root as NSString).deletingLastPathComponent) }
        try FileManager.default.createSymbolicLink(atPath: root + "/Products/Applications/Demo.app/x", withDestinationPath: target)
        #expect(throws: GuestCopy.Problem.self) { try GuestCopy.check(root) }
    }

    @Test func aFIFOIsRefused() throws {
        let root = try Self.root()
        defer { try? FileManager.default.removeItem(atPath: (root as NSString).deletingLastPathComponent) }
        #expect(mkfifo(root + "/Products/pipe", 0o600) == 0)
        #expect(throws: GuestCopy.Problem.notAFile("Products/pipe")) { try GuestCopy.check(root) }
    }

    @Test func theGuestInstallsTheProfilesWhereXcodeLooks() throws {
        let home = NSTemporaryDirectory() + "hangar-home-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: home) }
        try GuestJobRunner.installProfiles([
            JobProvisioningProfile(bundleID: "a", name: "A", uuid: "AAAA-1111", isMac: false, content: Data("ios".utf8)),
            JobProvisioningProfile(bundleID: "b", name: "B", uuid: "../../evil", isMac: true, content: Data("mac".utf8)),
        ], home: home)
        for directory in GuestJobRunner.profileDirectories(home: home) {
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory).sorted() == ["AAAA-1111.mobileprovision", "e.provisionprofile"])
        }
    }
}
