import Foundation
import HangarCore
import Synchronization
import Testing

@testable import HangarWorker

/// A VM Mac whose Xcode and clock the test moves, and whose image build and slot saving it scripts. `VMImageKeeper`
/// decides on the real storage directory of a `VMFixture`.
private final class Mac: Sendable {
    enum Outcome: Sendable {
        case built
        case fails(any Error & Sendable)
        /// Until its task is cancelled.
        case hangs
    }

    private struct State {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var outcomes: [Outcome] = []
        var orders: [VMImageKeeper.Order] = []
        var saved: [String] = []
        var imported: [String] = []
        var freeGB = 500.0
        var problem: String?
        var recordDuringBuild: VMImageKeeper.Record?
        var infoDuringBuild: VMImageBuildInfo?
    }

    let fixture: VMFixture
    let pool: VMSlotPool
    /// The macOS of the base image this Hangar pins, and this Mac's own.
    let pinned: String
    let hostMacOS: String
    private let state = Mutex(State())
    private let keeperBox = Mutex<VMImageKeeper?>(nil)
    var applications: String { fixture.root + "/Applications" }
    var recordPath: String { fixture.storage.images + "/" + VMImageKeeper.Record.fileName }

    /// Xcode 27.2 has its image; the App Store then brings 27.3.
    init(
        slots: Int = 2, xcode: (String, String)? = ("27.3", "17D50"), base: Bool = true, pinned: String = "26.6.2",
        hostMacOS: String = "27.3.1"
    ) throws {
        self.pinned = pinned
        self.hostMacOS = hostMacOS
        fixture = try VMFixture()
        pool = VMSlotPool(count: slots)
        for slot in 0..<slots { try fixture.saveSlot(slot) }
        if base { try fixture.addImage("vanilla-26.6.2", xcode: nil, build: nil, buildUser: nil, created: 0) }
        if let xcode { try install(xcode.0, xcode.1) }
        keeperBox.withLock { $0 = makeKeeper() }
    }

    var keeper: VMImageKeeper { keeperBox.withLock { $0! } }
    var orders: [VMImageKeeper.Order] { state.withLock { $0.orders } }
    /// "xcode-27.3 0" for each slot state saved.
    var saved: [String] { state.withLock { $0.saved } }
    var imported: [String] { state.withLock { $0.imported } }
    var recordDuringBuild: VMImageKeeper.Record? { state.withLock { $0.recordDuringBuild } }
    var infoDuringBuild: VMImageBuildInfo? { state.withLock { $0.infoDuringBuild } }

    func next(_ outcomes: Outcome...) { state.withLock { $0.outcomes = outcomes } }
    func setFree(_ gb: Double) { state.withLock { $0.freeGB = gb } }
    func setProblem(_ problem: String?) { state.withLock { $0.problem = problem } }
    func pass(minutes: Double) { state.withLock { $0.now += minutes * 60 } }

    /// The worker starts again: its memory is gone, the disk is not.
    func restart() { keeperBox.withLock { $0 = makeKeeper() } }

    func install(_ version: String, _ build: String, complete: Bool = true, minimumMacOS: String? = nil) throws {
        try? FileManager.default.removeItem(atPath: applications)
        try XcodeLocatorTests.makeXcode(
            in: URL(fileURLWithPath: applications), name: "Xcode.app", version: version, build: build, complete: complete,
            minimumMacOS: minimumMacOS)
    }

    /// Ticks every minute until `minutes` have passed, as the running worker does.
    func run(minutes: Int) async {
        for _ in 0..<minutes {
            _ = await keeper.tick()
            pass(minutes: 1)
        }
    }

    private func makeKeeper() -> VMImageKeeper {
        VMImageKeeper(
            host: fixture.host(
                FakeEngine(),
                settings: VMSettings(storage: fixture.storage.root, slots: pool.count, floorGB: 20, jobReserveGB: 20)),
            pool: pool,
            work: VMImageKeeper.Work(
                findXcode: { [applications] in VMSetupXcode.find(in: applications) },
                fingerprint: { XcodeFingerprint(path: $0) },
                build: { [unowned self] order, _ in try await build(order) },
                saveState: { [unowned self] image, slot, _ in
                    state.withLock { $0.saved.append("\(image.metadata.name) \(slot)") }
                    try markSaved(image, slot)
                },
                freeGB: { [unowned self] in state.withLock { $0.freeGB } },
                problem: { [unowned self] in state.withLock { $0.problem } },
                pinnedBase: OCIReference("ghcr.io/acme/vanilla:\(pinned)@sha256:" + String(repeating: "a", count: 64)),
                importBase: { [unowned self] reference, name, _ in
                    state.withLock { $0.imported.append(name) }
                    try fixture.addImage(name, xcode: nil, build: nil, buildUser: nil, created: 200, macOS: reference.tag!)
                },
                hostMacOS: hostMacOS),
            now: { [unowned self] in state.withLock { $0.now } })
    }

    private func build(_ order: VMImageKeeper.Order) async throws -> VMImage {
        let record = try? VMBundleFile.read(VMImageKeeper.Record.self, at: recordPath)
        let outcome = state.withLock { state -> Outcome in
            state.orders.append(order)
            state.recordDuringBuild = record
            state.infoDuringBuild = keeper.info
            return state.outcomes.isEmpty ? .built : state.outcomes.removeFirst()
        }
        switch outcome {
        case .built:
            let xcode = try VMImageBuilder.xcodeVersion(at: order.xcodePath)
            return try fixture.addImage(order.name, xcode: xcode.version, build: xcode.build)
        case .fails(let error): throw error
        case .hangs: while true { try await Task.sleep(for: .seconds(3600)) }
        }
    }

    private func markSaved(_ image: VMImage, _ slot: Int) throws {
        let directory = image.directory.slot(slot)
        try FileManager.default.createDirectory(atPath: directory.path, withIntermediateDirectories: true)
        try Data("state".utf8).write(to: URL(fileURLWithPath: directory.state))
        try VMBundleFile.write(
            VMSlotMetadata(
                macAddress: "", machineIdentifier: "", cpus: 4, memoryGB: 8, imageID: image.metadata.id, hostBuild: "25G83",
                savedAt: Date()),
            to: directory.metadata)
    }

    func cleanUp() { fixture.cleanUp() }
}

private struct BuildFailed: Error, CustomStringConvertible { var description: String { "the guest said no" } }

@Suite(.timeLimit(.minutes(1))) struct VMImageKeeperTests {
    /// The incident: the App Store replaced Xcode 27.2 with 27.3, and nobody was at the Mac.
    @Test func aNewXcodeGetsItsImageAndSlotStatesByItself() async throws {
        let mac = try Mac()
        defer { mac.cleanUp() }
        // What the last image was made with, and jobs rely on.
        var metadata = try mac.fixture.image().metadata
        metadata.simulatorRuntimes = ["iOS 27.2", "watchOS 27.0"]
        metadata.homebrew = true
        try VMBundleFile.write(metadata, to: mac.fixture.storage.image("xcode-27.2").metadata)
        mac.keeper.heard(paused: false)

        await mac.run(minutes: 2)
        // Not at once: the App Store may still be at it. The server hears that the image is on its way.
        #expect(mac.orders.isEmpty)
        #expect(mac.keeper.info == VMImageBuildInfo(state: "waiting", xcode: "27.3", xcodeBuild: "17D50"))

        await mac.run(minutes: 2)
        #expect(mac.orders == [VMImageKeeper.Order(
            base: "vanilla-26.6.2", xcodePath: mac.applications + "/Xcode.app", name: "xcode-27.3",
            platforms: ["iOS", "watchOS"], diskGB: 120, homebrew: true, metalToolchain: false)])
        #expect(mac.infoDuringBuild?.state == "building")
        #expect(mac.saved == ["xcode-27.3 0", "xcode-27.3 1"])

        await mac.run(minutes: 5)
        #expect(mac.orders.count == 1 && mac.saved.count == 2)
        #expect(mac.keeper.info == nil)
        #expect(mac.pool.freeCount == 2 && mac.pool.maintenanceCount == 0)
        #expect(!FileManager.default.fileExists(atPath: mac.recordPath))
    }

    /// The App Store writes the bundle over minutes: a half-written Xcode must not be copied into an image.
    @Test func anXcodeStillBeingInstalledIsLeftAlone() async throws {
        let mac = try Mac(xcode: nil)
        defer { mac.cleanUp() }
        mac.keeper.heard(paused: false)
        try mac.install("27.3", "17D50", complete: false)
        await mac.run(minutes: 10)
        #expect(mac.orders.isEmpty)
        // It changes at every look, then settles.
        for _ in 0..<5 {
            try mac.install("27.3", "17D50")
            await mac.run(minutes: 1)
        }
        #expect(mac.orders.isEmpty)
        await mac.run(minutes: 2)
        #expect(mac.orders.map(\.name) == ["xcode-27.3"])
    }

    /// The final 27.3 after its release candidate: same version, another build, and the old image is still there.
    @Test func anotherBuildOfTheSameVersionGetsAnImageOfItsOwnAndTheOldOneGoes() async throws {
        let mac = try Mac(xcode: ("27.2", "17C60"))
        defer { mac.cleanUp() }
        mac.keeper.heard(paused: false)
        await mac.run(minutes: 4)
        #expect(mac.orders.map(\.name) == ["xcode-27.2-17C60"])
        #expect(mac.fixture.host(FakeEngine()).image(forXcode: "27.2")?.metadata.xcodeBuild == "17C60")
        let sweep = DiskSweepPlan.vmStorage(
            mac.fixture.storage, settings: VMSettings(storage: mac.fixture.storage.root, slots: 2),
            context: SweepContext(
                now: Date(), xcodesNeeded: ["27.2"], hostXcodes: [InstalledXcode(version: "27.2", build: "17C60", path: "/x")]))
        #expect(sweep.map(\.label) == ["VM image xcode-27.2 (Xcode 27.2)"])
    }

    @Test(arguments: ["paused", "no server yet", "low disk", "no base", "not ready"])
    func itDoesNotBuildWhen(_ why: String) async throws {
        let mac = try Mac(base: why != "no base")
        defer { mac.cleanUp() }
        if why != "no server yet" { mac.keeper.heard(paused: why == "paused") }
        // 6 for the image, 2 slots of 8, a job of 20 in each and the floor of 20 make 82; simulators for iOS 17 more.
        if why == "low disk" { mac.setFree(98) }
        if why == "not ready" { mac.setProblem("the network filter is not loaded") }
        await mac.run(minutes: 5)
        #expect(mac.orders.isEmpty)
        #expect(mac.pool.maintenanceCount == 0)
        switch why {
        case "low disk":
            #expect(mac.keeper.info?.state == "failed")
            #expect(mac.keeper.info?.error == "only 98 GB free for VMs, and the image needs 99 GB (with the floor of 20 GB)")
            // The sweep or the owner made room.
            mac.setFree(99)
            await mac.run(minutes: 3)
            #expect(mac.orders.count == 1)
        case "no base": #expect(mac.keeper.info?.error?.hasPrefix("there is no base macOS image") == true)
        case "not ready": #expect(mac.keeper.info == nil)
        case "paused":
            #expect(mac.keeper.info?.state == "waiting")
            mac.keeper.heard(paused: false)
            await mac.run(minutes: 1)
            #expect(mac.orders.count == 1)
        default: #expect(mac.keeper.info?.state == "waiting")
        }
    }

    /// One slot and a queue of jobs: the image still gets its turn, and no job takes the slot between.
    @Test func aBusyMacKeepsTheNextFreeSlotForTheImage() async throws {
        let mac = try Mac(slots: 1)
        defer { mac.cleanUp() }
        mac.keeper.heard(paused: false)
        let job = try #require(mac.pool.acquire())
        await mac.run(minutes: 5)
        #expect(await mac.keeper.tick() == VMImageKeeper.slotInterval)
        #expect(mac.orders.isEmpty && mac.pool.maintenanceCount == 1)
        mac.pool.release(job)
        #expect(mac.pool.acquire() == nil)
        await mac.run(minutes: 1)
        #expect(mac.orders.count == 1)
        #expect(mac.pool.acquire() == 0)
    }

    @Test func aFailureIsReportedAndTriedAgainLaterEachTimeEvenAfterARestart() async throws {
        let mac = try Mac()
        defer { mac.cleanUp() }
        mac.keeper.heard(paused: false)
        mac.next(.fails(BuildFailed()), .fails(BuildFailed()), .fails(BuildFailed()))
        await mac.run(minutes: 3)
        #expect(mac.orders.count == 1)
        // Written before the build began: a worker that dies in it does not begin again at once for ever.
        #expect(mac.recordDuringBuild?.failures == 1)
        let info = try #require(mac.keeper.info)
        #expect(info.state == "failed" && info.error == "the guest said no" && info.failures == 1)
        #expect(mac.pool.freeCount == 2)
        await mac.run(minutes: 4)
        #expect(mac.orders.count == 1)
        await mac.run(minutes: 2)
        #expect(mac.orders.count == 2)

        // 15 minutes now, and a restart does not forget it.
        mac.restart()
        mac.keeper.heard(paused: false)
        await mac.run(minutes: 13)
        #expect(mac.orders.count == 2 && mac.keeper.info?.failures == 2)
        await mac.run(minutes: 5)
        #expect(mac.orders.count == 3)

        // Another Xcode starts afresh.
        try mac.install("27.4", "17E10")
        await mac.run(minutes: 3)
        #expect(mac.orders.map(\.name).last == "xcode-27.4")
        #expect(mac.keeper.info == nil)
    }

    /// The owner's own VMs take both places, or Xcode is replaced under the copy: nobody's failure.
    @Test(arguments: [VMError.tooManyVMs as any Error & Sendable, VMImageBuildError.xcodeChanged("/Applications/Xcode.app")])
    func whatPassesByItselfIsNotAFailure(_ error: any Error & Sendable) async throws {
        let mac = try Mac()
        defer { mac.cleanUp() }
        mac.keeper.heard(paused: false)
        mac.next(.fails(error))
        await mac.run(minutes: 3)
        #expect(mac.orders.count == 1 && mac.keeper.info?.state == "waiting" && mac.pool.freeCount == 2)
        #expect(!FileManager.default.fileExists(atPath: mac.recordPath))
        await mac.run(minutes: 6)
        #expect(mac.orders.count == 2 && mac.keeper.info == nil)
    }

    /// SIGTERM in the middle of a build: the slot is free, and the next worker does not count it as a failure.
    @Test func aStopEndsTheBuildWithoutATrace() async throws {
        let mac = try Mac()
        defer { mac.cleanUp() }
        mac.keeper.heard(paused: false)
        mac.next(.hangs)
        await mac.run(minutes: 2)
        let task = Task { await mac.keeper.run() }
        await WorkerLoopTests.eventually { mac.orders.count == 1 }
        // An update would kill the build as well: it has to wait.
        #expect(mac.keeper.isBusy && !mac.keeper.beginUpdate())
        task.cancel()
        await task.value
        #expect(mac.pool.freeCount == 2 && !mac.keeper.isBusy)
        #expect(!FileManager.default.fileExists(atPath: mac.recordPath))
    }

    @Test func nothingStartsWhileTheWorkerReplacesItself() async throws {
        let mac = try Mac()
        defer { mac.cleanUp() }
        mac.keeper.heard(paused: false)
        #expect(mac.keeper.beginUpdate())
        await mac.run(minutes: 5)
        #expect(mac.orders.isEmpty && mac.pool.freeCount == 2)
        mac.keeper.endUpdate()
        await mac.run(minutes: 1)
        #expect(mac.orders.count == 1)
    }

    /// `vm image build` by hand, in another process.
    @Test func anImageBeingBuiltByHandIsWaitedForNotBuiltTwice() async throws {
        let mac = try Mac()
        defer { mac.cleanUp() }
        mac.keeper.heard(paused: false)
        let partial = mac.fixture.storage.partialImage("xcode-27.3").path
        try FileManager.default.createDirectory(atPath: partial, withIntermediateDirectories: true)
        let lock = try VMPartialLock(partial)
        await mac.run(minutes: 5)
        #expect(mac.orders.isEmpty && mac.keeper.info?.state == "building")
        lock.release()
        await mac.run(minutes: 3)
        #expect(mac.orders.count == 1)
    }

    /// The new Xcode does not run on the base image's macOS, and this Hangar pins a newer one.
    @Test func aBaseImageTooOldForTheXcodeIsReplacedFirst() async throws {
        let mac = try Mac(xcode: nil, pinned: "27.0")
        defer { mac.cleanUp() }
        try mac.install("27.4", "17E10", minimumMacOS: "26.7")
        mac.keeper.heard(paused: false)
        await mac.run(minutes: 5)
        #expect(mac.imported == ["vanilla-27.0"])
        #expect(mac.orders.map(\.base) == ["vanilla-27.0"])
        #expect(mac.keeper.info == nil)
    }

    /// Nothing to import: say so at once, and copy no Xcode every two hours for nothing.
    @Test(arguments: [
        ("26.6.2", "27.3.1", "Xcode 27.4 needs macOS 27.0, and the base image vanilla-26.6.2 has 26.6.2 (25G83): this version of Hangar has no newer one."),
        ("27.4", "27.3.1", "Xcode 27.4 needs macOS 27.0, and the base image vanilla-26.6.2 has 26.6.2 (25G83): the newer one has macOS 27.4, which this Mac cannot run"),
    ])
    func withoutANewerBaseNothingIsTried(pinned: String, hostMacOS: String, reason: String) async throws {
        let mac = try Mac(xcode: nil, pinned: pinned, hostMacOS: hostMacOS)
        defer { mac.cleanUp() }
        try mac.install("27.4", "17E10", minimumMacOS: "27.0")
        mac.keeper.heard(paused: false)
        await mac.run(minutes: 5)
        #expect(mac.orders.isEmpty && mac.imported.isEmpty)
        let info = try #require(mac.keeper.info)
        #expect(info.state == "failed" && info.setupHelps == false && info.failures == 0)
        #expect(info.error?.hasPrefix(reason) == true, "\(info.error ?? "")")
    }

    /// A copy that was interrupted for good: a job waiting for its image must hear that it is not coming.
    @Test func anXcodeThatIsNeverCompleteIsReported() async throws {
        let mac = try Mac(xcode: nil)
        defer { mac.cleanUp() }
        try mac.install("27.4", "17E10", complete: false)
        mac.keeper.heard(paused: false)
        await mac.run(minutes: 59)
        #expect(mac.keeper.info?.state == "waiting")
        await mac.run(minutes: 3)
        #expect(mac.keeper.info?.state == "failed" && mac.keeper.info?.error?.contains("is not completely installed") == true)
    }

    /// The owner wants the Mac quiet: no VM boots to save a state, also not before the server has said whether it is.
    @Test func aPausedMacSavesNoSlotStates() async throws {
        let mac = try Mac(xcode: ("27.2", "17C52"))
        defer { mac.cleanUp() }
        #expect(!mac.keeper.postponeSlotState())
        try mac.fixture.saveSlot(0, hostBuild: "25G10")
        await mac.run(minutes: 1)
        mac.keeper.heard(paused: true)
        await mac.run(minutes: 5)
        #expect(mac.saved.isEmpty)
        mac.keeper.heard(paused: false)
        await mac.run(minutes: 1)
        #expect(mac.saved == ["xcode-27.2 0"])
        // A job that was still running when builds were paused leaves its slot stale.
        mac.keeper.heard(paused: true)
        try mac.fixture.saveSlot(1, hostBuild: "25G10")
        #expect(mac.keeper.postponeSlotState())
        await mac.run(minutes: 1)
        #expect(mac.saved.count == 1)
        mac.keeper.heard(paused: false)
        await mac.run(minutes: 1)
        #expect(mac.saved == ["xcode-27.2 0", "xcode-27.2 1"])
    }

    /// At start: a macOS update made them stale.
    @Test func staleSlotStatesAreSavedAsSlotsComeFree() async throws {
        let mac = try Mac(xcode: ("27.2", "17C52"))
        defer { mac.cleanUp() }
        mac.keeper.heard(paused: false)
        for slot in 0..<2 { try mac.fixture.saveSlot(slot, hostBuild: "25G10") }
        #expect(mac.pool.acquire(0))
        await mac.run(minutes: 2)
        #expect(mac.saved == ["xcode-27.2 1"])
        mac.pool.release(0)
        await mac.run(minutes: 2)
        #expect(mac.saved == ["xcode-27.2 1", "xcode-27.2 0"])
        #expect(mac.orders.isEmpty)
    }
}
