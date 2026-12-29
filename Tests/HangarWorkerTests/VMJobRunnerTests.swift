import Foundation
import HangarCore
import Logging
import Synchronization
import Testing

@testable import HangarWorker

@Suite(.timeLimit(.minutes(1))) struct VMLauncherTests {
    static func launcher(_ fixture: VMFixture, _ engine: FakeEngine, runner: RecordingProcessRunner = RecordingProcessRunner())
        -> VMLauncher
    {
        var launcher = VMLauncher(host: fixture.host(engine, runner: runner))
        launcher.pollInterval = .milliseconds(10)
        return launcher
    }

    @Test func aJobRestoresItsSlotsSavedStateOntoAClone() async throws {
        let fixture = try VMFixture()
        defer { fixture.cleanUp() }
        try fixture.saveSlot(0)
        let engine = FakeEngine()
        let job = fixture.storage.job(UUID())
        let vm = try await Self.launcher(fixture, engine).bootJob(image: try fixture.image(), slot: 0, job: job, user: "builder")

        let machine = try #require(engine.machines.first)
        let slot = try fixture.image().directory.slot(0)
        #expect(machine.calls == [.restore(slot.state)])
        #expect(machine.spec.disk == job.disk && machine.spec.nvram == job.nvram && machine.spec.share == job.share)
        #expect(machine.spec.macAddress == VMMACAddress.forSlot(0, machine: fixture.machineName))
        #expect(machine.spec.machineIdentifier == Data("slot-0".utf8))
        #expect(FileManager.default.contents(atPath: job.disk) == Data("slot".utf8))
        #expect(vm.address == "192.168.64.10")
        #expect(vm.note.hasPrefix("restored slot 0's saved state in "))
        #expect(!vm.slotIsStale)
    }

    @Test func aStateThatNoLongerRestoresFallsBackToAColdBootOfTheImage() async throws {
        let fixture = try VMFixture()
        defer { fixture.cleanUp() }
        try fixture.saveSlot(0)
        let engine = FakeEngine(restoreErrors: [.stateIncompatible("invalid argument")])
        let job = fixture.storage.job(UUID())
        let vm = try await Self.launcher(fixture, engine).bootJob(image: try fixture.image(), slot: 0, job: job, user: "builder")

        #expect(engine.machines.map(\.calls) == [[.restore(try fixture.image().directory.slot(0).state), .stop], [.start]])
        #expect(FileManager.default.contents(atPath: job.disk) == Data("disk".utf8))
        // The slot keeps its identity; its useless state is gone and it is saved again later.
        #expect(engine.machines[1].spec.macAddress == VMMACAddress.forSlot(0, machine: fixture.machineName))
        #expect(!FileManager.default.fileExists(atPath: try fixture.image().directory.slot(0).state))
        #expect(vm.slotIsStale)
        #expect(vm.note.contains("cold-booted") && vm.note.contains("did not restore"))
    }

    @Test func noStateOrAStaleOneColdBoots() async throws {
        for stale in [false, true] {
            let fixture = try VMFixture()
            defer { fixture.cleanUp() }
            if stale { try fixture.saveSlot(0, memoryGB: 4) }
            let engine = FakeEngine()
            let vm = try await Self.launcher(fixture, engine).bootJob(
                image: try fixture.image(), slot: 0, job: fixture.storage.job(UUID()), user: "builder")
            #expect(engine.machines.map(\.calls) == [[.start]])
            #expect(engine.machines[0].spec.memoryBytes == 8 << 30)
            #expect(vm.note.contains(stale ? "CPUs or memory changed" : "no saved state"))
            #expect(vm.slotIsStale)
        }
    }

    @Test func aBootThatNeverAnswersSSHStopsTheVM() async throws {
        let fixture = try VMFixture()
        defer { fixture.cleanUp() }
        let runner = RecordingProcessRunner()
        runner.script({ $0.executable == "/usr/bin/ssh" }, lines: [], exitCode: 255)
        var launcher = Self.launcher(fixture, FakeEngine(), runner: runner)
        launcher.bootDeadline = .milliseconds(200)
        let engine = launcher.host.engine as! FakeEngine
        await #expect(throws: VMError.self) {
            try await launcher.bootJob(image: try fixture.image(), slot: 0, job: fixture.storage.job(UUID()), user: "builder")
        }
        #expect(engine.machines.first?.calls == [.start, .stop])
    }

    /// A restored guest that never answers SSH is stopped, and its slot's state goes: every later job would restore it
    /// and fail the same way. This job cold-boots instead.
    @Test func aRestoreThatNeverAnswersSSHStopsTheVMAndColdBoots() async throws {
        let fixture = try VMFixture()
        defer { fixture.cleanUp() }
        try fixture.saveSlot(0)
        let engine = FakeEngine()
        let runner = RecordingProcessRunner()
        // SSH answers only once a VM was cold-booted.
        runner.script(
            { $0.executable == "/usr/bin/ssh" && !engine.machines.contains { $0.calls.contains(.start) } }, lines: [],
            exitCode: 255)
        var launcher = Self.launcher(fixture, engine, runner: runner)
        launcher.restoreDeadline = .milliseconds(200)
        let slot = try fixture.image().directory.slot(0)
        let vm = try await launcher.bootJob(image: try fixture.image(), slot: 0, job: fixture.storage.job(UUID()), user: "builder")

        #expect(engine.machines.map(\.calls) == [[.restore(slot.state), .stop], [.start]])
        #expect(!FileManager.default.fileExists(atPath: slot.state))
        #expect(vm.slotIsStale)
        #expect(vm.note.contains("cold-booted") && vm.note.contains("did not come up"))
    }

    /// The Secure Enclave refuses to decrypt a saved state while a screen is locked ("permission denied"): the job
    /// cold-boots as the slot, and the state stays, because it restores again once the Mac is unlocked.
    @Test func aStateUnreadableWhileTheScreenIsLockedIsKept() async throws {
        let fixture = try VMFixture()
        defer { fixture.cleanUp() }
        try fixture.saveSlot(0)
        let engine = FakeEngine(restoreErrors: [.stateUnreadable("failed to restore with error “permission denied”")])
        var launcher = VMLauncher(host: fixture.host(engine, screenIsLocked: { true }))
        launcher.pollInterval = .milliseconds(10)
        let job = fixture.storage.job(UUID())
        let slot = try fixture.image().directory.slot(0)
        let vm = try await launcher.bootJob(image: try fixture.image(), slot: 0, job: job, user: "builder")

        #expect(engine.machines.map(\.calls) == [[.restore(slot.state), .stop], [.start]])
        #expect(engine.machines[1].spec.macAddress == VMMACAddress.forSlot(0, machine: fixture.machineName))
        #expect(engine.machines[1].spec.machineIdentifier == Data("slot-0".utf8))
        #expect(FileManager.default.contents(atPath: job.disk) == Data("disk".utf8))
        #expect(FileManager.default.fileExists(atPath: slot.state))
        #expect(!vm.slotIsStale)
        #expect(vm.note.contains("cold-booted") && vm.note.contains("screen is locked"))
    }

    /// "Permission denied" with every screen unlocked is not the lock: the state goes and is saved again, as any
    /// state that does not restore.
    @Test func aStateUnreadableWithTheScreenUnlockedIsSavedAgain() async throws {
        let fixture = try VMFixture()
        defer { fixture.cleanUp() }
        try fixture.saveSlot(0)
        let engine = FakeEngine(restoreErrors: [.stateUnreadable("permission denied")])
        var launcher = VMLauncher(host: fixture.host(engine, screenIsLocked: { false }))
        launcher.pollInterval = .milliseconds(10)
        let slot = try fixture.image().directory.slot(0)
        let vm = try await launcher.bootJob(image: try fixture.image(), slot: 0, job: fixture.storage.job(UUID()), user: "builder")

        #expect(engine.machines.map(\.calls) == [[.restore(slot.state), .stop], [.start]])
        #expect(!FileManager.default.fileExists(atPath: slot.state))
        #expect(vm.slotIsStale)
        #expect(vm.note.contains("did not restore"))
    }

    /// Two macOS VMs already run: the job waits for room (`bootWaitingForRoom`), and the slot's state is kept.
    @Test func aRestoreRefusedForWantOfRoomKeepsTheState() async throws {
        let fixture = try VMFixture()
        defer { fixture.cleanUp() }
        try fixture.saveSlot(0)
        let engine = FakeEngine(restoreErrors: [.tooManyVMs])
        await #expect(throws: VMError.tooManyVMs) {
            try await Self.launcher(fixture, engine).bootJob(
                image: try fixture.image(), slot: 0, job: fixture.storage.job(UUID()), user: "builder")
        }
        #expect(engine.machines.map(\.calls) == [[.restore(try fixture.image().directory.slot(0).state), .stop]])
        #expect(FileManager.default.fileExists(atPath: try fixture.image().directory.slot(0).state))
    }

    @Test func preparingASlotGivesItItsOwnIdentityAndSavesItsState() async throws {
        let fixture = try VMFixture()
        defer { fixture.cleanUp() }
        let runner = RecordingProcessRunner()
        runner.script({ $0.arguments.last?.contains("vm.loadavg") == true }, lines: ["builder", "{ 0.12 0.30 0.50 }"])
        let engine = FakeEngine()
        var launcher = Self.launcher(fixture, engine, runner: runner)
        launcher.host.clock = ImmediateClock()
        let image = try fixture.image()
        try await launcher.prepareSlot(image: image, slot: 1)

        let slot = image.directory.slot(1)
        #expect(engine.machines.first?.calls == [.start, .save(slot.state), .stop])
        let metadata = try VMBundleFile.read(VMSlotMetadata.self, at: slot.metadata)
        #expect(metadata.macAddress == VMMACAddress.forSlot(1, machine: fixture.machineName))
        #expect(metadata.imageID == image.metadata.id && metadata.hostBuild == "25G83")
        #expect(metadata.cpus == 4 && metadata.memoryGB == 8)
        #expect(engine.machines[0].spec.share == slot.share)
        #expect(FileManager.default.fileExists(atPath: slot.disk) && FileManager.default.fileExists(atPath: slot.state))
        #expect(VMDoctor.slotState(image: image, slot: 1, host: launcher.host).hasPrefix("saved "))
    }

    @Test func theLoadAverageReads() {
        #expect(VMLauncher.oneMinuteLoad("{ 0.52 0.61 0.80 }") == 0.52)
        #expect(VMLauncher.oneMinuteLoad("garbage") == nil)
    }
}

/// A clock whose sleeps return at once (only the real elapsed time advances).
struct ImmediateClock: Clock {
    typealias Instant = ContinuousClock.Instant
    var now: Instant { ContinuousClock.now }
    var minimumResolution: Duration { .zero }
    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        try Task.checkCancellation()
        await Task.yield()
    }
}

/// A clock whose sleeps return at once, each after `onSleep` was told its number (from 1): a test changes what the next
/// look finds. Its time moves on only by what was slept.
struct SteppedClock: Clock {
    let onSleep: @Sendable (Int) -> Void
    private let sleeps = Sleeps()
    private let start = ContinuousClock.now

    private final class Sleeps: Sendable { let state = Mutex((count: 0, slept: Duration.zero)) }

    init(onSleep: @escaping @Sendable (Int) -> Void) { self.onSleep = onSleep }

    /// How long the sleeps would have taken in all.
    var slept: Duration { sleeps.state.withLock { $0.slept } }
    var now: ContinuousClock.Instant { start + slept }
    var minimumResolution: Duration { .zero }
    func sleep(until deadline: ContinuousClock.Instant, tolerance: Duration?) async throws {
        try Task.checkCancellation()
        onSleep(sleeps.state.withLock {
            $0.slept = max($0.slept, start.duration(to: deadline))
            $0.count += 1
            return $0.count
        })
        await Task.yield()
    }
}

@Suite(.timeLimit(.minutes(1))) struct VMJobRunnerTests {
    struct Setup {
        let fixture: VMFixture
        let engine = FakeEngine()
        let runner = RecordingProcessRunner()
        let connection = FakeTokenConnection()
        let launcher: FakeSessionLauncher
        let identity: VMIdentityStore
        let pool = VMSlotPool(count: 1)

        init(identity withIdentity: Bool = true, saved: Bool = true, script: @escaping @Sendable (FakeGuestSession, String) -> Void) throws {
            fixture = try VMFixture()
            if saved { try fixture.saveSlot(0) }
            launcher = FakeSessionLauncher(script: script)
            identity = VMIdentityStore(dataDirectory: fixture.root)
            if withIdentity { try identity.save(p12: Data("p12".utf8), password: SensitiveText("pw")) }
        }

        func jobRunner(
            readiness: @escaping @Sendable () -> String? = { nil }, grace: Duration = .seconds(5), timeout: Duration? = nil,
            clock: any Clock<Duration> = ContinuousClock()
        ) -> VMJobRunner {
            var launcherConfig = VMLauncher(host: fixture.host(engine, runner: runner))
            launcherConfig.host.clock = clock
            launcherConfig.pollInterval = .milliseconds(10)
            var jobRunner = VMJobRunner(
                launcher: launcherConfig, connection: connection, serverURL: URL(string: "http://mini:8787")!,
                identity: identity, slots: pool, workerBinary: "/usr/local/bin/hangar-worker", sessions: launcher,
                readiness: readiness, cancelGrace: grace)
            if let timeout { jobRunner.jobTimeout = timeout }
            return jobRunner
        }

        var jobDirectories: [String] { (try? FileManager.default.contentsOfDirectory(atPath: fixture.storage.jobs)) ?? [] }
    }

    static let key = AppStoreConnectKey(keyID: "ADMIN1", issuerID: "issuer", privateKey: "-----BEGIN PRIVATE KEY-----\nADMIN\n-----END PRIVATE KEY-----")

    /// An iOS archive, as the server assigns it to a VM Mac: with its App Store Connect key, for the host's export.
    static func archive() -> JobAssignment {
        var assignment = WorkerLoopTests.assignment()
        assignment.appStoreConnectKey = key
        return assignment
    }

    /// Answers the bundle with a result line, as `run-job` does.
    static func succeeding(_ session: FakeGuestSession, _ line: String) {
        guard line.hasPrefix("{") else { return }
        session.print("guest log line")
        session.print(GuestJobRunner.resultLine(JobResult(status: .succeeded, outputs: ["k": "v"])))
        session.end(0)
    }

    @Test func aJobRunsInItsVMWithAOneJobTokenAndTheCloneIsGoneAfterwards() async throws {
        let setup = try Setup(script: Self.succeeding)
        defer { setup.fixture.cleanUp() }
        let assignment = Self.archive()
        let result = await setup.jobRunner().run(assignment, cancelled: { false }, stopReason: { nil })

        #expect(result == JobResult(status: .succeeded, outputs: ["k": "v"]))
        #expect(setup.connection.issued == [assignment.job.id])
        #expect(setup.connection.revoked == [assignment.job.id])
        // The guest reported its own result; the host did not finish the job on top of it.
        #expect(setup.connection.base.result == nil)
        #expect(setup.engine.machines.first?.calls.last == .stop)
        #expect(setup.jobDirectories.isEmpty)
        #expect(setup.pool.freeCount == 1)

        let session = try #require(setup.launcher.commands.first)
        #expect(session.arguments.contains("-R"))
        #expect(session.arguments.contains { $0.hasPrefix("127.0.0.1:8787:127.0.0.1:") })
        #expect(session.arguments.suffix(3) == ["builder@192.168.64.10", "--", "./.hangar/bin/hangar-worker vm run-job"])
        #expect(!session.arguments.joined().contains("hgj_job-token"))

        let bundleLine = try #require(setup.launcher.sessions.first?.sent.first)
        let bundle = try JSONCoding.decoder.decode(GuestJobBundle.self, from: Data(bundleLine.utf8))
        #expect(bundle.token == "hgj_job-token")
        // The guest's copy of the assignment never has the server's App Store Connect key.
        var guestCopy = assignment
        guestCopy.appStoreConnectKey = nil
        #expect(bundle.assignment == guestCopy)
        #expect(!bundleLine.contains("ADMIN"))
        #expect(!bundleLine.contains("\"signing\""))
        #expect(bundle.serverURL == URL(string: "http://127.0.0.1:8787")!)
        #expect(bundle.identity == GuestIdentity(p12: Data("p12".utf8), password: "pw"))
        #expect(bundle.vmNote?.hasPrefix("VM: restored slot 0's saved state") == true)
        #expect(bundle.machineName == "test-mac (VM)")

        // Handed over as admin (name, clock, entropy on standard input), then the worker binary copied in.
        let commands = setup.runner.commands
        let handOver = try #require(commands.first { $0.arguments.last?.contains("scutil --set ComputerName test-mac-vm0") == true })
        #expect(handOver.arguments.contains("admin@192.168.64.10"))
        #expect(handOver.standardInput != nil)
        #expect(commands.contains { $0.executable == "/bin/sh" && $0.arguments[1].contains("< /usr/local/bin/hangar-worker") })
    }

    @Test func aCancelledJobTellsTheGuestWhichReportsItself() async throws {
        let setup = try Setup { session, line in
            if line.hasPrefix("cancel") {
                session.print(GuestJobRunner.resultLine(JobResult(status: .cancelled)))
                session.end(0)
            }
        }
        defer { setup.fixture.cleanUp() }
        let result = await setup.jobRunner().run(Self.archive(), cancelled: { true }, stopReason: { nil })
        #expect(result.status == .cancelled)
        #expect(setup.launcher.sessions.first?.sent.last == "cancel")
        #expect(setup.jobDirectories.isEmpty)
    }

    @Test func aGuestThatIgnoresTheCancelIsStoppedAndTheHostReportsIt() async throws {
        let setup = try Setup { _, _ in }
        defer { setup.fixture.cleanUp() }
        let result = await setup.jobRunner(grace: .milliseconds(100)).run(
            Self.archive(), cancelled: { true }, stopReason: { "hangar-worker on test-mac was stopped (SIGTERM)" })
        #expect(result == JobResult(status: .cancelled, failureReason: "hangar-worker on test-mac was stopped (SIGTERM)"))
        #expect(setup.connection.base.result == result)
        #expect(setup.launcher.sessions.first?.wasTerminated == true)
        #expect(setup.engine.machines.first?.calls.last == .stop)
        #expect(setup.connection.revoked.count == 1)
    }

    @Test func aJobPastItsTimeoutIsCancelledWithTheReason() async throws {
        let setup = try Setup { session, line in
            if line.hasPrefix("cancel ") {
                session.print(GuestJobRunner.resultLine(JobResult(status: .cancelled, failureReason: String(line.dropFirst(7)))))
                session.end(0)
            }
        }
        defer { setup.fixture.cleanUp() }
        let result = await setup.jobRunner(timeout: .milliseconds(50)).run(
            Self.archive(), cancelled: { false }, stopReason: { nil })
        #expect(result.status == .cancelled)
        #expect(result.failureReason?.contains("VM job timeout on test-mac") == true)
    }

    @Test func aVMThatStopsMidJobFailsIt() async throws {
        let setup = try Setup { _, line in
            guard line.hasPrefix("{") else { return }
        }
        defer { setup.fixture.cleanUp() }
        let engine = setup.engine
        let task = Task { await setup.jobRunner().run(Self.archive(), cancelled: { false }, stopReason: { nil }) }
        while setup.launcher.sessions.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        engine.machines.first?.stopOnItsOwn(.error("Internal Virtualization error"))
        let result = await task.value
        #expect(result.status == .failed)
        #expect(result.failureReason == "the build VM stopped: Internal Virtualization error")
        #expect(setup.connection.base.result == result)
        #expect(setup.jobDirectories.isEmpty)
    }

    @Test func aGuestThatExitsWithoutAResultFailsTheJob() async throws {
        let setup = try Setup { session, line in if line.hasPrefix("{") { session.end(255) } }
        defer { setup.fixture.cleanUp() }
        let result = await setup.jobRunner().run(Self.archive(), cancelled: { false }, stopReason: { nil })
        #expect(result.failureReason == "the build VM stopped responding (SSH dropped)")
    }

    @Test func aVMThatDoesNotBootFailsTheJobAndCleansUp() async throws {
        let setup = try Setup(saved: false, script: Self.succeeding)
        defer { setup.fixture.cleanUp() }
        setup.runner.script({ $0.executable == "/usr/bin/ssh" }, lines: [], exitCode: 255)
        // The cold boot never answers SSH: shorten the wait through a launcher with a tiny deadline.
        var launcher = VMLauncher(host: setup.fixture.host(setup.engine, runner: setup.runner))
        launcher.bootDeadline = .milliseconds(100)
        launcher.pollInterval = .milliseconds(10)
        let quick = VMJobRunner(
            launcher: launcher, connection: setup.connection, serverURL: URL(string: "http://mini:8787")!,
            identity: setup.identity, slots: setup.pool, workerBinary: "/bin/true", sessions: setup.launcher,
            cancelGrace: .seconds(1))
        let result = await quick.run(Self.archive(), cancelled: { false }, stopReason: { nil })
        #expect(result.status == .failed)
        #expect(result.failureReason?.hasPrefix("could not start the build VM on test-mac: the VM did not answer SSH") == true)
        #expect(setup.connection.base.result == result)
        #expect(setup.connection.revoked.count == 1)
        #expect(setup.jobDirectories.isEmpty)
        #expect(setup.launcher.sessions.isEmpty)
        #expect(setup.pool.freeCount == 1)
    }

    // MARK: Hand-over

    static func isPreparation(_ command: ProcessCommand) -> Bool { command.arguments.last?.contains("sudo -n date -u ") == true }
    static func isBinaryCopy(_ command: ProcessCommand) -> Bool { command.executable == "/bin/sh" }
    static let bannerTimeout = "Connection timed out during banner exchange"

    /// Under heavy load an ssh connection right after the one that found the VM up can still time out. Nothing of the
    /// job has run by then, so one lost connection must not end it.
    @Test func aConnectionLostDuringTheHandOverIsMadeAgain() async throws {
        let setup = try Setup(script: Self.succeeding)
        defer { setup.fixture.cleanUp() }
        // The preparation's first two connections and the copy's first one fail.
        let failures = Mutex((preparation: 2, copy: 1))
        setup.runner.script({ command in
            failures.withLock { left in
                if Self.isPreparation(command), left.preparation > 0 { left.preparation -= 1; return true }
                if Self.isBinaryCopy(command), left.copy > 0 { left.copy -= 1; return true }
                return false
            }
        }, lines: [Self.bannerTimeout], exitCode: 255)
        let clock = SteppedClock { _ in }
        let record = LogRecord()
        var jobRunner = setup.jobRunner(clock: clock)
        jobRunner.logger = record.logger
        // 2026-12-29 10:00:00 UTC, a minute later at every look.
        let looks = Mutex(0)
        jobRunner.now = { Date(timeIntervalSince1970: 1_798_538_400 + 60 * Double(looks.withLock { $0 += 1; return $0 - 1 })) }
        let result = await jobRunner.run(Self.archive(), cancelled: { false }, stopReason: { nil })

        #expect(result.status == .succeeded, "\(result)")
        // The guest's clock is set to the time of the try that reaches it, not of the first one.
        let times = setup.runner.commands.filter(Self.isPreparation).compactMap { $0.arguments.last?.firstMatch(of: /date -u ([0-9.]+)/)?.1 }
        #expect(times == ["122910002026.00", "122910012026.00", "122910022026.00"])
        #expect(setup.runner.commands.filter(Self.isBinaryCopy).count == 2)
        let warnings = record.messages.withLock { $0.filter { $0.level == .warning }.map(\.message) }
        #expect(warnings.count == 2 && warnings.allSatisfy { $0.contains(Self.bannerTimeout) && $0.contains("trying again") }, "\(warnings)")
    }

    @Test func aVMThatStaysOutOfReachDuringTheHandOverFailsTheJobAfterABoundedTime() async throws {
        let setup = try Setup(script: Self.succeeding)
        defer { setup.fixture.cleanUp() }
        setup.runner.script(Self.isPreparation, lines: [Self.bannerTimeout], exitCode: 255)
        let clock = SteppedClock { _ in }
        let result = await setup.jobRunner(clock: clock).run(Self.archive(), cancelled: { false }, stopReason: { nil })

        #expect(result.status == .failed)
        let reason = try #require(result.failureReason)
        #expect(reason.hasPrefix("could not start the build VM on test-mac: prepare the VM: ssh could not reach the VM"), "\(reason)")
        #expect(reason.contains(Self.bannerTimeout) && reason.contains("tried again for 90 s"), "\(reason)")
        #expect(setup.launcher.sessions.isEmpty)
        #expect(setup.pool.freeCount == 1)
    }

    /// The command ran in the guest and said no: asking again would only hide why.
    @Test func aHandOverCommandThatFailsInTheGuestIsFinalAtOnce() async throws {
        let setup = try Setup(script: Self.succeeding)
        defer { setup.fixture.cleanUp() }
        setup.runner.script(Self.isPreparation, lines: ["sudo: a password is required"], exitCode: 1)
        let result = await setup.jobRunner(clock: SteppedClock { _ in }).run(
            Self.archive(), cancelled: { false }, stopReason: { nil })
        #expect(result.failureReason
            == "could not start the build VM on test-mac: prepare the VM: exited with status 1: sudo: a password is required")
        #expect(setup.runner.commands.filter(Self.isPreparation).count == 1)
    }

    @Test func aJobCancelledWhileItsVMIsOutOfReachEndsAsCancelled() async throws {
        let setup = try Setup(script: Self.succeeding)
        defer { setup.fixture.cleanUp() }
        setup.runner.script(Self.isPreparation, lines: [Self.bannerTimeout], exitCode: 255)
        let stop = StopFlag()
        let clock = SteppedClock { sleep in if sleep == 2 { stop.set(.guestStopped) } }
        let result = await setup.jobRunner(clock: clock).run(
            Self.archive(), cancelled: { stop.value != nil }, stopReason: { "stopped" })
        #expect(result == JobResult(status: .cancelled, failureReason: "stopped"))
        // No connection is made after the cancel.
        #expect(setup.runner.commands.filter(Self.isPreparation).count == 2)
        #expect(setup.engine.machines.first?.calls.last == .stop)
    }

    /// The server's identity comes in the assignment and goes to the guest in the bundle, not in the bundle's copy of
    /// the assignment; a worker's own identity overrides it.
    @Test func theServersIdentityReachesTheGuestUnlessTheWorkerHasItsOwn() async throws {
        let server = JobSigningIdentity(p12: Data("server-p12".utf8), password: "server-pw")
        var assignment = Self.archive()
        assignment.signingIdentity = server
        var expected = assignment
        expected.signingIdentity = nil
        expected.appStoreConnectKey = nil

        let plain = try Setup(identity: false, script: Self.succeeding)
        defer { plain.fixture.cleanUp() }
        #expect(await plain.jobRunner().run(assignment, cancelled: { false }, stopReason: { nil }).status == .succeeded)
        let line = try #require(plain.launcher.sessions.first?.sent.first)
        let bundle = try JSONCoding.decoder.decode(GuestJobBundle.self, from: Data(line.utf8))
        #expect(bundle.identity == GuestIdentity(p12: server.p12, password: server.password))
        #expect(bundle.assignment == expected)
        #expect(bundle.assignment.signingIdentity == nil)

        let overridden = try Setup(identity: true, script: Self.succeeding)
        defer { overridden.fixture.cleanUp() }
        #expect(await overridden.jobRunner().run(assignment, cancelled: { false }, stopReason: { nil }).status == .succeeded)
        let other = try #require(overridden.launcher.sessions.first?.sent.first)
        let overriddenBundle = try JSONCoding.decoder.decode(GuestJobBundle.self, from: Data(other.utf8))
        #expect(overriddenBundle.identity == GuestIdentity(p12: Data("p12".utf8), password: "pw"))
    }

    @Test func nothingStartsWhenVMBuildsAreNotReadyOrTheImageOrIdentityIsMissing() async throws {
        let setup = try Setup(identity: false, script: Self.succeeding)
        defer { setup.fixture.cleanUp() }
        var result = await setup.jobRunner(readiness: { "the VM network filter is not installed" }).run(
            Self.archive(), cancelled: { false }, stopReason: { nil })
        #expect(result.failureReason == "VM builds are not ready on test-mac: the VM network filter is not installed")

        var assignment = Self.archive()
        assignment.workflow.xcode = "28.0"
        result = await setup.jobRunner().run(assignment, cancelled: { false }, stopReason: { nil })
        #expect(result.failureReason?.contains("no VM image with Xcode 28.0") == true)

        // An archive needs a development identity (the server's, or this worker's own): without one a fresh VM would
        // create a certificate.
        result = await setup.jobRunner().run(Self.archive(), cancelled: { false }, stopReason: { nil })
        #expect(result.failureReason?.contains("Settings › Signing") == true)
        #expect(setup.connection.issued.isEmpty)
        #expect(setup.engine.machines.isEmpty)
    }

    @Test func aStaleSlotIsSavedAgainAfterTheJob() async throws {
        let setup = try Setup(saved: false, script: Self.succeeding)
        defer { setup.fixture.cleanUp() }
        setup.runner.script({ $0.arguments.last?.contains("vm.loadavg") == true }, lines: ["builder", "{ 0.10 0.10 0.10 }"])
        var launcher = VMLauncher(host: setup.fixture.host(setup.engine, runner: setup.runner))
        launcher.pollInterval = .milliseconds(10)
        launcher.host.clock = ImmediateClock()
        let jobRunner = VMJobRunner(
            launcher: launcher, connection: setup.connection, serverURL: URL(string: "http://mini:8787")!,
            identity: setup.identity, slots: setup.pool, workerBinary: "/bin/true", sessions: setup.launcher,
            cancelGrace: .seconds(1))
        let result = await jobRunner.run(Self.archive(), cancelled: { false }, stopReason: { nil })
        #expect(result.status == .succeeded)
        #expect(setup.engine.machines.count == 2)
        #expect(setup.engine.machines[1].calls.contains { if case .save = $0 { true } else { false } })
        #expect(FileManager.default.fileExists(atPath: try setup.fixture.image().directory.slot(0).state))
    }

    /// While the screen is locked, a job that could not read the slot's state does not save it again afterwards:
    /// that held the slot for minutes after every job and made a state just as unreadable until the Mac is unlocked.
    @Test func aSlotUnreadableWhileLockedIsNotSavedAgainAfterTheJob() async throws {
        let setup = try Setup(script: Self.succeeding)
        defer { setup.fixture.cleanUp() }
        let engine = FakeEngine(restoreErrors: [.stateUnreadable("permission denied")])
        var launcher = VMLauncher(host: setup.fixture.host(engine, runner: setup.runner, screenIsLocked: { true }))
        launcher.pollInterval = .milliseconds(10)
        launcher.host.clock = ImmediateClock()
        let jobRunner = VMJobRunner(
            launcher: launcher, connection: setup.connection, serverURL: URL(string: "http://mini:8787")!,
            identity: setup.identity, slots: setup.pool, workerBinary: "/bin/true", sessions: setup.launcher,
            cancelGrace: .seconds(1))
        let result = await jobRunner.run(Self.archive(), cancelled: { false }, stopReason: { nil })
        #expect(result.status == .succeeded)
        #expect(engine.machines.map { $0.calls.first } == [.restore(try setup.fixture.image().directory.slot(0).state), .start])
        #expect(!engine.machines.contains { $0.calls.contains { if case .save = $0 { true } else { false } } })
        #expect(FileManager.default.fileExists(atPath: try setup.fixture.image().directory.slot(0).state))
        #expect(setup.pool.acquire() == 0)
    }

    /// A runner whose `slotWait` has always passed, and whose waits take no time.
    static func impatientRunner(
        _ setup: Setup, engine: FakeEngine, slots: VMSlotPool, onSleep: @escaping @Sendable (Int) -> Void
    ) -> VMJobRunner {
        var launcher = VMLauncher(host: setup.fixture.host(engine, runner: setup.runner))
        launcher.pollInterval = .milliseconds(10)
        launcher.host.clock = SteppedClock(onSleep: onSleep)
        var jobRunner = VMJobRunner(
            launcher: launcher, connection: setup.connection, serverURL: URL(string: "http://mini:8787")!,
            identity: setup.identity, slots: slots, workerBinary: "/bin/true", sessions: setup.launcher,
            cancelGrace: .seconds(1))
        jobRunner.slotWait = .zero
        return jobRunner
    }

    @Test func aMacAlreadyRunningTwoVMsMakesTheJobWaitNotFail() async throws {
        let setup = try Setup(saved: false, script: Self.succeeding)
        defer { setup.fixture.cleanUp() }
        let engine = FakeEngine(startErrors: [.tooManyVMs, .tooManyVMs])
        var launcher = VMLauncher(host: setup.fixture.host(engine, runner: setup.runner))
        launcher.pollInterval = .milliseconds(10)
        launcher.host.clock = ImmediateClock()
        var jobRunner = VMJobRunner(
            launcher: launcher, connection: setup.connection, serverURL: URL(string: "http://mini:8787")!,
            identity: setup.identity, slots: setup.pool, workerBinary: "/bin/true", sessions: setup.launcher,
            cancelGrace: .seconds(1))
        jobRunner.roomRetry = .milliseconds(10)
        let result = await jobRunner.run(Self.archive(), cancelled: { false }, stopReason: { nil })
        #expect(result.status == .succeeded)
        #expect(engine.machines.prefix(3).map { $0.calls.first } == [.start, .start, .start])
    }

    /// One slot, held by an image build for longer than a job waits for a busy one: with no wait at all, every look comes
    /// after the deadline, as on a Mac that slept. The build ends with a newer image, and the sweep takes the old one
    /// before the job gets the slot.
    @Test func aJobWaitsOutAnImageBuildAndRunsInTheImageThereIsThen() async throws {
        let setup = try Setup(saved: false, script: Self.succeeding)
        defer { setup.fixture.cleanUp() }
        let slot = try #require(setup.pool.acquireForMaintenance())
        let jobRunner = Self.impatientRunner(setup, engine: setup.engine, slots: setup.pool) { [fixture = setup.fixture, pool = setup.pool] sleep in
            guard sleep == 3 else { return }
            do {
                try fixture.addImage("xcode-27.3", xcode: "27.3", build: "17D50")
                try FileManager.default.removeItem(atPath: fixture.storage.image("xcode-27.2").path)
            } catch { Issue.record(error) }
            pool.release(slot)
        }
        let result = await jobRunner.run(Self.archive(), cancelled: { false }, stopReason: { nil })
        #expect(result.status == .succeeded, "\(result)")
        #expect(setup.engine.machines.first?.calls.first == .start)
        #expect(setup.pool.freeCount == 1)
    }

    /// The job has a slot, but an image build's VM is one of the two macOS allows.
    @Test func aJobWithASlotWaitsOutAnImageBuildThatTakesItsRoom() async throws {
        let setup = try Setup(saved: false, script: Self.succeeding)
        defer { setup.fixture.cleanUp() }
        let engine = FakeEngine(startErrors: [.tooManyVMs, .tooManyVMs])
        let pool = VMSlotPool(count: 2)
        let slot = try #require(pool.acquireForMaintenance())
        let jobRunner = Self.impatientRunner(setup, engine: engine, slots: pool) { sleep in
            if sleep == 2 { pool.release(slot) }
        }
        let result = await jobRunner.run(Self.archive(), cancelled: { false }, stopReason: { nil })
        #expect(result.status == .succeeded, "\(result)")
        #expect(engine.machines.prefix(3).map { $0.calls.first } == [.start, .start, .start])
        #expect(pool.freeCount == 2)
    }

    @Test func aJobCancelledAsTheImageBuildEndsTakesNoSlot() async throws {
        let setup = try Setup(saved: false, script: Self.succeeding)
        defer { setup.fixture.cleanUp() }
        let slot = try #require(setup.pool.acquireForMaintenance())
        let stop = StopFlag()
        let jobRunner = Self.impatientRunner(setup, engine: setup.engine, slots: setup.pool) { [pool = setup.pool] sleep in
            guard sleep == 2 else { return }
            stop.set(.guestStopped)
            pool.release(slot)
        }
        let result = await jobRunner.run(Self.archive(), cancelled: { stop.value != nil }, stopReason: { "stopped" })
        #expect(result == JobResult(status: .cancelled, failureReason: "stopped"))
        #expect(setup.engine.machines.isEmpty)
        #expect(setup.pool.freeCount == 1)
    }

    /// The wait counts from the look that finds the build gone: a job that got the slot first must not end it.
    @Test func aWaitForRoomStartsWhenTheImageBuildEnds() {
        let start = ContinuousClock.now
        var wait = VMJobRunner.RoomWait(limit: .seconds(10), now: start)
        let looks = [(false, 9), (true, 900), (false, 1800), (false, 1809), (false, 1810)]
        let over = looks.map { wait.isOver(imageBuild: $0.0, now: start + .seconds($0.1)) }
        #expect(over == [false, false, false, false, true])
    }

    @Test func slotsAreTakenLowestFirstAndGivenBack() {
        let pool = VMSlotPool(count: 2)
        #expect(pool.acquire() == 0)
        #expect(pool.acquire(1))
        #expect(pool.acquire() == nil)
        #expect(!pool.acquire(1))
        pool.release(0)
        #expect(pool.freeCount == 1)
        #expect(pool.acquire() == 0)
    }

    @Test func guestNamesAreHostNames() {
        #expect(VMJobRunner.guestName(machine: "rurzobuk-max", slot: 1) == "rurzobuk-max-vm1")
        #expect(VMJobRunner.guestName(machine: "Adam's Mac mini", slot: 0) == "Adam-s-Mac-mini-vm0")
    }
}

@Suite(.timeLimit(.minutes(1))) struct VMDoctorTests {
    @Test func slotsAreReadyOnlyWithTheFilterAndAJobImage() throws {
        let fixture = try VMFixture()
        defer { fixture.cleanUp() }
        let host = fixture.host(FakeEngine())
        let identity = VMIdentityStore(dataDirectory: fixture.root)

        var doctor = VMDoctor(host: host, identity: identity, networkFilterProblem: { nil })
        var report = doctor.report(runningJobs: 0)
        #expect(report.slots == 1 && report.freeSlots == 1 && report.configuredSlots == 1)
        #expect(report.networkFilter && report.problem == nil)
        #expect(report.images == [VMImageInfo(name: "xcode-27.2", macOS: "26.6.2 (25G83)", xcode: "27.2", xcodeBuild: "17C52", simulatorRuntimes: ["iOS 27.2"])])
        #expect(doctor.report(runningJobs: 1).freeSlots == 0)

        // The worker's image build holds the slot; the checklist row tells an older server's page.
        doctor.imageBuild = { VMImageBuildInfo(state: "failed", xcode: "27.3", error: "no space") }
        doctor.heldSlots = { 1 }
        report = doctor.report(runningJobs: 0)
        #expect(report.slots == 1 && report.freeSlots == 0 && report.heldSlots == 1 && report.problem == nil)
        #expect(report.imageBuild?.error == "no space")
        #expect(report.checks.first { $0.id == "imageBuild" }?.detail == "no space")
        doctor.imageBuild = { nil }
        doctor.heldSlots = { 0 }

        doctor.networkFilterProblem = { "the VM network filter is not installed" }
        report = doctor.report(runningJobs: 0)
        #expect(report.slots == 0 && report.freeSlots == 0 && !report.networkFilter)
        #expect(report.problem == "the VM network filter is not installed")

        // No identity of its own is needed: the server sends its own. One the worker holds is reported as an override.
        #expect(!report.ownIdentity)
        try identity.save(p12: Data("p12".utf8), password: SensitiveText("pw"))
        #expect(doctor.report(runningJobs: 0).ownIdentity)
    }

    /// With VM builds on, the host's keychain signs nothing: the heartbeat neither lists its identities nor runs
    /// codesign.
    @Test func aVMHostSkipsTheKeychainProbes() async throws {
        let fixture = try VMFixture()
        defer { fixture.cleanUp() }
        let runner = DoctorTests.scriptedRunner()
        runner.script(DoctorTests.isFindIdentity, lines: [DoctorTests.identityLine])
        let vm = VMDoctor(host: fixture.host(FakeEngine()), identity: VMIdentityStore(dataDirectory: fixture.root),
            networkFilterProblem: { nil })
        let report = await Doctor(
            runner: runner, locator: XcodeLocator(runner: RecordingProcessRunner(), applicationsDirectory: "/nonexistent"),
            dataDirectory: NSTemporaryDirectory(), vm: vm
        ).report(runningJobIDs: [])
        #expect(report.vm?.slots == 1)
        #expect(report.signingIdentities.isEmpty && !report.canSignWithoutPrompt)
        #expect(!runner.commands.contains { DoctorTests.isFindIdentity($0) || $0.executable.hasSuffix("codesign") })
    }

    @Test func aBaseImageAloneIsNotEnough() throws {
        let fixture = try VMFixture(buildUser: nil, xcode: nil)
        defer { fixture.cleanUp() }
        let report = VMDoctor(host: fixture.host(FakeEngine()), identity: VMIdentityStore(dataDirectory: fixture.root),
            networkFilterProblem: { nil }).report(runningJobs: 0)
        #expect(report.slots == 0)
        #expect(report.problem?.hasPrefix("no VM image with Xcode yet: run `sudo ") == true)
        #expect(report.problem?.hasSuffix(" vm setup`") == true)
        #expect(report.images.isEmpty)
    }

    @Test func theChecklistShowsEveryMissingPieceAtOnceWithItsCommand() throws {
        let fixture = try VMFixture(buildUser: nil, xcode: nil)
        defer { fixture.cleanUp() }
        let commands = WorkerCommandLine(binary: "/Users/adam/.local/bin/hangar-worker")
        let report = VMDoctor(
            host: fixture.host(FakeEngine(unavailable: VMError.entitlementMissing.description)),
            identity: VMIdentityStore(dataDirectory: fixture.root),
            networkFilterProblem: { "the VM network filter is not installed: run `sudo x vm network install`" },
            commands: commands
        ).report(runningJobs: 0)
        #expect(report.checks.map(\.id) == ["settings", "entitlement", "storage", "networkFilter", "image"])
        #expect(report.checks.map(\.ok) == [true, false, true, false, false])
        // The first problem is still the one older servers show.
        #expect(report.problem?.contains("com.apple.security.virtualization") == true)
        #expect(report.problem?.contains("install-server.sh") == true)
        let image = try #require(report.checks.last)
        #expect(image.command == "sudo /Users/adam/.local/bin/hangar-worker vm setup")
        #expect(report.setupCommand == "sudo /Users/adam/.local/bin/hangar-worker vm setup")
    }

    @Test func slotStatesAreAnOptionalRow() throws {
        let fixture = try VMFixture()
        defer { fixture.cleanUp() }
        let report = VMDoctor(
            host: fixture.host(FakeEngine()), identity: VMIdentityStore(dataDirectory: fixture.root),
            networkFilterProblem: { nil }
        ).report(runningJobs: 0)
        let states = try #require(report.checks.last)
        #expect(states.id == "slotStates" && !states.ok && !states.required)
        #expect(states.detail.contains("xcode-27.2 slot 0"))
        // Jobs run without a saved state, so the Mac is ready.
        #expect(report.problem == nil && report.slots == 1)
    }

    @Test func aBinaryWithoutTheEntitlementReportsIt() throws {
        let fixture = try VMFixture()
        defer { fixture.cleanUp() }
        let report = VMDoctor(
            host: fixture.host(FakeEngine(unavailable: VMError.entitlementMissing.description)),
            identity: VMIdentityStore(dataDirectory: fixture.root), networkFilterProblem: { nil }
        ).report(runningJobs: 0)
        #expect(report.problem?.contains("com.apple.security.virtualization") == true)
    }

    @Test func maintenanceSweepsLeftoverClones() throws {
        let fixture = try VMFixture()
        defer { fixture.cleanUp() }
        let id = UUID()
        try FileManager.default.createDirectory(atPath: fixture.storage.job(id).share, withIntermediateDirectories: true)
        #expect(VMMaintenance.sweep(storage: fixture.storage).contains("swept leftover VM clone \(id.uuidString)"))
    }

    @Test func theHostPicksTheImageWithTheRequestedXcode() throws {
        let fixture = try VMFixture()
        defer { fixture.cleanUp() }
        let host = fixture.host(FakeEngine())
        #expect(host.image(forXcode: "27.2")?.metadata.name == "xcode-27.2")
        #expect(host.image(forXcode: "27")?.metadata.name == "xcode-27.2")
        #expect(host.image(forXcode: "26.4")?.metadata.name == "xcode-27.2")
        #expect(host.image(forXcode: "27.3") == nil)
    }
}
