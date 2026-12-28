import Foundation
import HangarCore
import Synchronization
import Testing

@testable import HangarServer
@testable import HangarWorker

/// The tools of the Mac and of the VM an image is made in. The guest is as strict as the one of the incident: without
/// Xcode in place, or with a quarantined one or one that holds a file Apple did not seal, its `xcodebuild` never gets
/// anywhere.
private final class UpdatedMac: ProcessRunner {
    private struct State {
        var licensed = true
        var build = ""
        var guestHasXcode = false
    }

    private let state = Mutex(State())
    let engine = FakeEngine()
    let applications: String
    var xcode: String { applications + "/Xcode.app" }

    init(applications: String) { self.applications = applications }

    func setLicensed(_ licensed: Bool) { state.withLock { $0.licensed = licensed } }

    /// Downloaded with Safari and dragged into place, as the owner does.
    func install(_ version: String, _ build: String, minimumMacOS: String) throws {
        try? FileManager.default.removeItem(atPath: xcode)
        try XcodeLocatorTests.makeXcode(
            in: URL(fileURLWithPath: applications), name: "Xcode.app", version: version, build: build, minimumMacOS: minimumMacOS)
        let flag = "01c1;00000000;Safari;X"
        #expect(setxattr(tool, "com.apple.quarantine", flag, flag.utf8.count, 0, 0) == 0)
        // And a project was built with it already.
        try Data().write(to: URL(fileURLWithPath: xcode + stray))
        state.withLock {
            $0 = State()
            $0.build = build
        }
    }

    private var tool: String { xcode + "/Contents/Developer/usr/bin/xcodebuild" }
    /// What Xcode's build service leaves in its own bundle.
    private let stray = "/Contents/MacOS/App.dependency-scan.dia"

    func run(_ command: ProcessCommand, onLine: @escaping @Sendable (String) -> Void) async throws -> ProcessOutcome {
        let script = command.arguments.last ?? ""
        switch command.executable {
        case "/bin/cp": return try await LiveProcessRunner().run(command, onLine: onLine)
        case "/usr/bin/codesign":
            if FileManager.default.fileExists(atPath: script + stray) {
                return ProcessOutcome(exitCode: 1, output: "a sealed resource is missing or invalid\nfile added: \(script + stray)")
            }
        case tool:
            let licensed = state.withLock { $0.licensed }
            if command.arguments == ["-license", "check"], !licensed { return ProcessOutcome(exitCode: 69, output: "") }
        case "/bin/sh" where script.contains("/usr/bin/tar"):
            let copy = script.components(separatedBy: "tar -C ").dropFirst().first?.components(separatedBy: " -cf").first ?? ""
            let intact = FileManager.default.fileExists(atPath: copy + "/Xcode.app/Contents/MacOS/Xcode")
                && !FileManager.default.fileExists(atPath: copy + "/Xcode.app" + stray)
            state.withLock { $0.guestHasXcode = intact && script.contains("xattr -s -d com.apple.quarantine") }
        case "/usr/bin/ssh":
            if script.contains("xcodebuild"), !state.withLock({ $0.guestHasXcode }) {
                return ProcessOutcome(exitCode: 1, output: "xcodebuild hangs in _dyld_start")
            }
            if script.contains("sw_vers") {
                return ProcessOutcome(
                    exitCode: 0, output: "26.6.2\n25G83\nBuild version \(state.withLock { $0.build })\n{\"runtimes\":[]}")
            }
            if script.contains("shutdown") { engine.machines.last?.stopOnItsOwn(.guestStopped) }
        default: break
        }
        return ProcessOutcome(exitCode: 0, output: "")
    }
}

/// Skips the waits between two looks; a time limit still never runs out.
private struct PollingClock: Clock {
    var now: ContinuousClock.Instant { ContinuousClock.now }
    var minimumResolution: Duration { .zero }
    func sleep(until deadline: ContinuousClock.Instant, tolerance: Duration?) async throws {
        guard now.duration(to: deadline) < .seconds(30) else { return try await ContinuousClock().sleep(until: deadline) }
        try Task.checkCancellation()
        await Task.yield()
    }
}

/// Xcode 27.3 becomes 27.4 on the only build Mac, through the worker's image keeper, its report and the server's
/// scheduler. Only the tools, the VM and the clock are fakes.
@Suite(.timeLimit(.minutes(1))) struct XcodeUpdateTests {
    @Test func anXcodeUpdateStrandsNoBuild() async throws {
        let fixture = try VMFixture()
        defer { fixture.cleanUp() }
        let mac = UpdatedMac(applications: fixture.root + "/Applications")
        let time = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
        let now: @Sendable () -> Date = { time.withLock { $0 } }

        // The worker.
        try fixture.addImage("vanilla-26.6.2", xcode: nil, build: nil, buildUser: nil, created: 0)
        try fixture.addImage("xcode-27.3", xcode: "27.3", build: "27C47")
        try FileManager.default.removeItem(atPath: fixture.storage.image("xcode-27.2").path)
        let lease = VMMACAddress.leaseForm(VMMACAddress.forSlot(0xb0, machine: fixture.machineName))
        try "{\n\tname=vm\n\tip_address=192.168.64.99\n\thw_address=1,\(lease)\n\tidentifier=1,\(lease)\n\tlease=0x6a000000\n}\n"
            .write(toFile: fixture.leases, atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(atPath: fixture.storage.keys, withIntermediateDirectories: true)
        for key in [fixture.storage.privateKey, fixture.storage.publicKey] { try Data("key".utf8).write(to: URL(fileURLWithPath: key)) }
        var host = fixture.host(mac.engine, runner: mac)
        host.clock = PollingClock()
        let pool = VMSlotPool(count: host.settings.slots)
        let applications = mac.applications
        let keeper = VMImageKeeper(host: host, pool: pool, work: VMImageKeeper.Work(
            findXcode: { VMSetupXcode.find(in: applications) }, fingerprint: { XcodeFingerprint(path: $0) },
            build: { [host] order, progress in
                try await VMImageBuilder(host: host, progress: progress).build(
                    from: order.base, xcodePath: order.xcodePath, name: order.name, platforms: order.platforms)
            },
            saveState: { _, _, _ in }, freeGB: { 500 }, problem: { nil }, importBase: { _, _, _ in }, hostMacOS: "27.3.1"), now: now)
        var vmDoctor = VMDoctor(host: host, identity: VMIdentityStore(dataDirectory: fixture.root), networkFilterProblem: { nil })
        vmDoctor.imageBuild = { keeper.info }
        vmDoctor.heldSlots = { pool.maintenanceCount }
        let readiness = XcodeReadiness(runner: mac, now: now)
        readiness.heard(paused: false)
        let doctor = Doctor(
            runner: mac, locator: XcodeLocator(runner: mac, applicationsDirectory: applications), knownTools: [],
            dataDirectory: fixture.root, now: now, vm: vmDoctor, readiness: readiness)

        // The server.
        let database = try Database(path: ":memory:")
        try database.migrate()
        let builds = BuildRepository(database: database)
        let machines = MachineRepository(database: database)
        let machine = try machines.create(name: "Max").0
        _ = try machines.setVMBuilds(id: machine.id, true)
        let app = try AppRepository(database: database).create(
            CreateAppRequest(name: "Demo", repoURL: "https://example.com/r.git", appStoreConnectAppID: "1"))
        let scheduler = SchedulerLoop(builds: builds, machines: machines, events: EventBus(), config: SchedulerConfig(), now: now)
        func deploy(_ number: Int, xcode: String) throws -> UUID {
            let buildID = UUID()
            let action = WorkflowAction(scheme: "App", platform: .iOS, export: .appStoreConnect)
            let job = Job(id: UUID(), buildID: buildID, action: action, status: .queued, createdAt: now())
            try builds.insert(
                Build(
                    id: buildID, appID: app.id, workflow: "release", ref: "main", commit: "abc", buildNumber: number,
                    status: .queued, createdAt: now(), jobs: [job]),
                workflow: Workflow(project: "App.xcodeproj", xcode: xcode, actions: [action]))
            return job.id
        }
        /// A minute of both: the keeper's look, a heartbeat and a tick.
        func pass(minutes: Int) async throws {
            for _ in 0..<minutes {
                _ = await keeper.tick()
                time.withLock { $0 += 60 }
                try machines.updateReport(id: machine.id, report: await doctor.report(runningJobIDs: []), seenAt: now())
                keeper.heard(paused: false)
                await readiness.settle()
                try await scheduler.tick()
            }
        }
        /// The Xcode the job was given to `Max` with; nil while it waits. The job then counts as done.
        func builtWith(_ id: UUID, asking requested: String) throws -> String? {
            guard try #require(try builds.job(id: id)).status == .assigned else { return nil }
            _ = try builds.transitionJob(id: id, from: [.assigned], to: .cancelled, at: now())
            let report = try #require(try machines.find(nameOrID: "Max")?.report)
            return XcodeVersion.pick(report.vm?.xcodeVersions ?? [], requested: requested)
        }
        func note(_ id: UUID) throws -> String? { try builds.job(id: id)?.queueNote }

        try mac.install("27.3", "27C47", minimumMacOS: "26.6")
        try await pass(minutes: 1)
        let before = try deploy(1, xcode: "27.3")
        try await pass(minutes: 1)
        #expect(try builtWith(before, asking: "27.3") == "27.3")

        // The update, whose license nobody has accepted yet on the Mac itself.
        try mac.install("27.4", "27E10", minimumMacOS: "26.6")
        mac.setLicensed(false)
        let updated = try deploy(2, xcode: "27.4")
        try await pass(minutes: 1)
        #expect(try note(updated)?.contains("about to build its VM image with Xcode 27.4") == true)
        try await pass(minutes: 4)
        #expect(host.images().map(\.metadata.name).sorted() == ["vanilla-26.6.2", "xcode-27.3", "xcode-27.4"], "\(keeper.info?.error ?? "")")
        #expect(try builtWith(updated, asking: "27.4") == nil)
        #expect(try note(updated)?.contains("Xcode 27.4, which exports the archive, needs its license accepted") == true)

        mac.setLicensed(true)
        // One report has xcodebuild asked again, the next one knows.
        try await pass(minutes: 2)
        #expect(try builtWith(updated, asking: "27.4") == "27.4")

        // The sweep takes the old image; a workflow that still names 27.3 goes on with 27.4.
        try FileManager.default.removeItem(atPath: fixture.storage.image("xcode-27.3").path)
        let pinned = try deploy(3, xcode: "27.3")
        try await pass(minutes: 1)
        #expect(try builtWith(pinned, asking: "27.3") == "27.4")
    }
}
