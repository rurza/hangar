import Foundation
import HangarCore
import Testing

@testable import HangarServer

@Suite struct SchedulerTests {
    static let start = Date(timeIntervalSince1970: 1_800_000_000)

    func job(
        _ offset: TimeInterval = 0, xcode: String = "27.2", tools: [String] = [], pinned: UUID? = nil,
        simulator: Platform? = nil, capabilities: Set<String> = [], needsXcodeAccount: Bool = false
    ) -> QueuedJob {
        QueuedJob(
            id: UUID(), buildID: UUID(), createdAt: Self.start.addingTimeInterval(offset), xcode: xcode, tools: tools,
            pinnedMachineID: pinned, simulatorPlatform: simulator, requiredCapabilities: capabilities,
            needsXcodeAccount: needsXcodeAccount)
    }

    func machine(
        _ name: String, isOnline: Bool = true, freeSlots: Int = 1, runningJobs: Int = 0,
        xcodeVersions: [String] = ["27.2.1"], tools: Set<String> = ["git"], freeDiskGB: Double = 100,
        performanceCores: Int = 8, onACPower: Bool = false, canSign: Bool = true, simulatorRuntimes: [String] = [],
        capabilities: Set<String> = [WorkerCapability.testActions], paused: Bool = false,
        vm: Bool = false, vmNotReady: String? = nil, recentlySeen: Bool = false, imageBuild: VMImageBuildInfo? = nil
    ) -> MachineSnapshot {
        MachineSnapshot(
            id: UUID(), name: name, isOnline: isOnline, freeSlots: freeSlots, runningJobs: runningJobs,
            xcodeVersions: xcodeVersions, tools: tools, freeDiskGB: freeDiskGB, performanceCores: performanceCores,
            onACPower: onACPower, canSign: canSign, simulatorRuntimes: simulatorRuntimes,
            capabilities: capabilities, paused: paused, vm: vm, vmNotReady: vmNotReady,
            recentlySeen: recentlySeen, imageBuild: imageBuild)
    }

    /// A machine whose worker reports VM builds, as `SchedulerLoop.snapshot` sees it.
    func vmMachine(
        _ vm: VMReport, maxConcurrentJobs: Int = 1, runningJobs: Int = 0, freeDiskGB: Double = 400,
        hostCanSign: Bool = true, vmBuilds: Bool = true
    ) -> MachineSnapshot {
        let report = MachineReport(
            macOSVersion: "26.6", xcodes: [InstalledXcode(version: "26.1", build: "A", path: "/Applications/Xcode.app")],
            chip: "M4", performanceCores: 10, memoryGB: 32, freeDiskGB: freeDiskGB, onACPower: true,
            tools: ["swiftlint": "0.57"], canSignWithoutPrompt: hostCanSign, runningJobIDs: [],
            simulatorRuntimes: ["visionOS 26.1"], capabilities: [WorkerCapability.testActions], vm: vm)
        let machine = Machine(
            id: UUID(), name: "Mini", maxConcurrentJobs: maxConcurrentJobs, lastSeenAt: Self.start, report: report,
            createdAt: Self.start, vmBuilds: vmBuilds)
        return SchedulerLoop.snapshot(machine, runningJobs: runningJobs, now: Self.start)
    }

    /// A heartbeat that reports `vm` does not make a VM Mac: the owner allows VM builds (security review H1).
    @Test func aVMMacTheOwnerHasNotAllowedTakesNoJobs() {
        let mini = vmMachine(VMReport(
            slots: 2, configuredSlots: 2, freeSlots: 2, storageFreeGB: 200, networkFilter: true, images: [Self.image]),
            vmBuilds: false)
        #expect(Scheduler.ineligibility(of: job(), on: mini, minFreeDiskGB: 20)
            == [.vmNotReady(SchedulerLoop.vmBuildsNotAllowed)])
    }

    static let image = VMImageInfo(
        name: "xcode-27.2", macOS: "26.6.2 (25G83)", xcode: "27.2", xcodeBuild: "27C5", simulatorRuntimes: ["iOS 27.2"])

    @Test func aVMMacIsJudgedByItsVMsNotItsHost() {
        let vm = VMReport(slots: 2, configuredSlots: 2, freeSlots: 1, storageFreeGB: 150, networkFilter: true, images: [
            Self.image,
            VMImageInfo(name: "xcode-26.4", macOS: "26.6.2", xcode: "26.4", simulatorRuntimes: ["iOS 26.4", "iOS 27.2"]),
            VMImageInfo(name: "vanilla", macOS: "26.6.2"),
        ])
        let snapshot = vmMachine(vm, maxConcurrentJobs: 1, runningJobs: 1, freeDiskGB: 900)
        #expect(snapshot.vm)
        #expect(snapshot.vmNotReady == nil)
        // Its slots, not the machine's job limit.
        #expect(snapshot.freeSlots == 1)
        #expect(snapshot.xcodeVersions == ["27.2", "26.4"])
        #expect(snapshot.simulatorRuntimes == ["iOS 26.4", "iOS 27.2"])
        #expect(snapshot.freeDiskGB == 150)
        #expect(snapshot.canSign)
        #expect(vmMachine(vm, runningJobs: 3).freeSlots == 0)
    }

    /// A VM Mac signs in its VMs with the server's identity: a host keychain that cannot sign (an owner-run Mac, a
    /// keychain problem) keeps no job off it.
    @Test func aVMMacIsNotJudgedByItsHostKeychain() {
        let vm = VMReport(slots: 2, configuredSlots: 2, freeSlots: 2, storageFreeGB: 150, networkFilter: true, images: [Self.image])
        let snapshot = vmMachine(vm, hostCanSign: false)
        #expect(snapshot.canSign)
        let jobs = [job(), job(1, simulator: .iOS)]
        #expect(Scheduler.plan(jobs: jobs, machines: [snapshot], minFreeDiskGB: 20).assignments.count == 2)
    }

    /// On a host, only a job that signs there waits for a Mac that can sign: an archive or a macOS test. A
    /// simulator test signs ad hoc.
    @Test func onlyJobsThatSignOnTheHostNeedItsKeychain() {
        let workflow = Workflow(
            project: "Demo.xcodeproj", xcode: "27.2",
            actions: [
                WorkflowAction(scheme: "Demo", platform: .iOS, export: .appStoreConnect),
                .test(scheme: "Tests", platform: .iOS), .test(scheme: "MacTests", platform: .macOS),
            ])
        let queued = workflow.actions.map {
            SchedulerLoop.queuedJob(
                id: UUID(), buildID: UUID(), createdAt: Self.start, action: $0, workflow: workflow, pinned: nil,
                teamKey: true)
        }
        #expect(queued.map(\.signsOnHost) == [true, false, true])
        let cannotSign = machine("Mini", freeSlots: 3, canSign: false, simulatorRuntimes: ["iOS 27.2"])
        let plan = Scheduler.plan(jobs: queued, machines: [cannotSign], minFreeDiskGB: 20)
        #expect(plan.assignments == [Assignment(jobID: queued[1].id, machineID: cannotSign.id)])
        #expect(plan.waiting[queued[0].id] == ["Mini": [.cannotSign]])
        #expect(plan.waiting[queued[2].id] == ["Mini": [.cannotSign]])
    }

    @Test func aMacWithoutVMBuildsIsSnapshottedAsBefore() {
        let report = MachineReport(
            macOSVersion: "26.6", xcodes: [InstalledXcode(version: "27.2", build: "A", path: "/Applications/Xcode.app")],
            chip: "M4", performanceCores: 10, memoryGB: 32, freeDiskGB: 300, onACPower: true, tools: ["git": "2"],
            canSignWithoutPrompt: true, runningJobIDs: [], simulatorRuntimes: ["iOS 27.2"])
        let machine = Machine(
            id: UUID(), name: "Mini", maxConcurrentJobs: 2, lastSeenAt: Self.start, report: report, createdAt: Self.start)
        let snapshot = SchedulerLoop.snapshot(machine, runningJobs: 1, now: Self.start)
        #expect(!snapshot.vm)
        #expect(snapshot.vmNotReady == nil)
        #expect(snapshot.freeSlots == 1)
        #expect(snapshot.xcodeVersions == ["27.2"])
        #expect(snapshot.tools == ["git"])
        #expect(snapshot.freeDiskGB == 300)
    }

    @Test func aVMMacWithTwoReadySlotsTakesTwoJobs() {
        let vm = VMReport(slots: 2, configuredSlots: 2, freeSlots: 2, storageFreeGB: 150, networkFilter: true, images: [Self.image])
        let mini = vmMachine(vm, maxConcurrentJobs: 1)
        let (first, second, third) = (job(0), job(1), job(2))
        let plan = Scheduler.plan(jobs: [first, second, third], machines: [mini], minFreeDiskGB: 20)
        #expect(plan.assignments == [
            Assignment(jobID: first.id, machineID: mini.id), Assignment(jobID: second.id, machineID: mini.id),
        ])
        #expect(plan.waiting[third.id] == ["Mini": [.busy]])
    }

    @Test func aVMMacWithNoReadySlotSaysWhyInsteadOfBusy() {
        let filter = "the network filter is not installed: run hangar-worker isolate"
        let vm = VMReport(slots: 0, configuredSlots: 1, freeSlots: 0, storageFreeGB: 150, networkFilter: false,
            problem: filter, images: [Self.image])
        #expect(Scheduler.ineligibility(of: job(), on: vmMachine(vm), minFreeDiskGB: 20) == [.vmNotReady(filter)])
        #expect(Ineligibility.vmNotReady(filter).description == "VM builds not ready: \(filter)")
        var unexplained = vm
        unexplained.problem = nil
        #expect(Scheduler.ineligibility(of: job(), on: vmMachine(unexplained), minFreeDiskGB: 20)
            == [.vmNotReady("no VM slot is ready")])
        // Paused still comes first; and it is a problem to fix, not a wait.
        let paused = machine("Mini", freeSlots: 0, paused: true, vm: true, vmNotReady: filter)
        #expect(Scheduler.ineligibility(of: job(), on: paused, minFreeDiskGB: 20) == [.paused, .vmNotReady(filter)])
        #expect(!HangarServerApp.passingReasons(.vmNotReady(filter)))
    }

    @Test func aVMMacMatchesXcodeAgainstItsImages() {
        let vm = VMReport(slots: 1, configuredSlots: 1, freeSlots: 1, storageFreeGB: 150, networkFilter: true, images: [Self.image])
        let mini = vmMachine(vm)
        #expect(Scheduler.ineligibility(of: job(xcode: "27.2"), on: mini, minFreeDiskGB: 20).isEmpty)
        #expect(Scheduler.ineligibility(of: job(xcode: "27"), on: mini, minFreeDiskGB: 20).isEmpty)
        // The host's Xcode 26.1 does not count.
        #expect(Scheduler.ineligibility(of: job(xcode: "27.3"), on: mini, minFreeDiskGB: 20) == [.noVMImage("27.3")])
        #expect(Ineligibility.noVMImage("27.3").description == "no VM image with Xcode 27.3")
        #expect(!HangarServerApp.passingReasons(.noVMImage("27.3")))
    }

    @Test func aVMMacNeedsNoToolsButItsImagesSimulators() {
        let vm = VMReport(slots: 1, configuredSlots: 1, freeSlots: 1, storageFreeGB: 150, networkFilter: true, images: [Self.image])
        let mini = vmMachine(vm)
        #expect(Scheduler.ineligibility(of: job(tools: ["xcodegen", "swiftlint"]), on: mini, minFreeDiskGB: 20).isEmpty)
        #expect(Scheduler.ineligibility(of: job(tools: ["xcodegen"]), on: machine("Host", tools: []), minFreeDiskGB: 20)
            == [.toolMissing("xcodegen")])
        #expect(Scheduler.ineligibility(of: job(simulator: .iOS), on: mini, minFreeDiskGB: 20).isEmpty)
        // The host has a visionOS runtime; the images do not.
        #expect(Scheduler.ineligibility(of: job(simulator: .visionOS), on: mini, minFreeDiskGB: 20)
            == [.simulatorMissing("visionOS")])
    }

    @Test func aVMMacChecksItsVMStorageAndNeedsATeamKey() {
        let low = VMReport(slots: 1, configuredSlots: 1, freeSlots: 1, storageFreeGB: 12.5, networkFilter: true, images: [Self.image])
        #expect(Scheduler.ineligibility(of: job(), on: vmMachine(low, freeDiskGB: 900), minFreeDiskGB: 20)
            == [.lowDisk(freeGB: 12.5, minimumGB: 20)])
        let roomy = VMReport(slots: 1, configuredSlots: 1, freeSlots: 1, storageFreeGB: 150, networkFilter: true, images: [Self.image])
        #expect(Scheduler.ineligibility(of: job(), on: vmMachine(roomy, freeDiskGB: 5), minFreeDiskGB: 20).isEmpty)
        #expect(Scheduler.ineligibility(of: job(needsXcodeAccount: true), on: vmMachine(roomy), minFreeDiskGB: 20)
            == [.needsTeamKey])
    }

    @Test func aPausedMacGetsNoJobAndTheJobWaits() throws {
        let queued = job()
        let paused = machine("Mini", performanceCores: 12, paused: true)
        let plan = Scheduler.plan(jobs: [queued], machines: [paused], minFreeDiskGB: 20)
        #expect(plan.assignments.isEmpty)
        let reasons = try #require(plan.waiting[queued.id])
        #expect(reasons == ["Mini": [.paused]])
        #expect(Scheduler.queueNote(reasons) == "Mini: builds paused")
        // Another Mac takes it, though the paused one ranks higher.
        let laptop = machine("MacBook", performanceCores: 4)
        #expect(Scheduler.plan(jobs: [queued], machines: [paused, laptop], minFreeDiskGB: 20).assignments
            == [Assignment(jobID: queued.id, machineID: laptop.id)])
        // A job pinned to the paused Mac waits for it.
        let pinned = job(pinned: paused.id)
        let pinnedPlan = Scheduler.plan(jobs: [pinned], machines: [paused, laptop], minFreeDiskGB: 20)
        #expect(pinnedPlan.assignments.isEmpty)
        #expect(pinnedPlan.waiting[pinned.id] == ["Mini": [.paused]])
    }

    @Test func pausedComesFirstAndOtherReasonsStillShow() {
        let busy = machine("Mini", freeSlots: 0, runningJobs: 1, xcodeVersions: ["26.1"], paused: true)
        #expect(Scheduler.ineligibility(of: job(), on: busy, minFreeDiskGB: 20)
            == [.paused, .busy, .xcodeMissing("27.2")])
        #expect(Scheduler.queueNote(["Mini": [.paused, .busy]]) == "Mini: builds paused, busy")
        // Offline says only that, as before.
        #expect(Scheduler.ineligibility(of: job(), on: machine("Mini", isOnline: false, paused: true), minFreeDiskGB: 20)
            == [.offline])
    }

    @Test func pausedDelaysLikeBusyAndLowDisk() {
        #expect(HangarServerApp.passingReasons(.paused))
        #expect(HangarServerApp.passingReasons(.busy))
        #expect(!HangarServerApp.passingReasons(.offline))
    }

    /// The guest has no Xcode account, whatever the host has; a local Mac signs with its owner's.
    @Test func anArchiveWithAnIndividualKeySkipsAVMMac() throws {
        let queued = job(needsXcodeAccount: true)
        let vm = machine("Mini", performanceCores: 12, vm: true)
        let plan = Scheduler.plan(jobs: [queued], machines: [vm], minFreeDiskGB: 20)
        #expect(plan.assignments.isEmpty)
        let reasons = try #require(plan.waiting[queued.id])
        #expect(reasons == ["Mini": [.needsTeamKey]])
        #expect(Scheduler.queueNote(reasons)
            == "Mini: needs a team App Store Connect key (with an issuer ID): a VM has no Xcode account")
        let laptop = machine("MacBook", performanceCores: 4)
        #expect(Scheduler.plan(jobs: [queued], machines: [vm, laptop], minFreeDiskGB: 20).assignments
            == [Assignment(jobID: queued.id, machineID: laptop.id)])
        #expect(Scheduler.plan(jobs: [job()], machines: [vm], minFreeDiskGB: 20).assignments.count == 1)
    }

    @Test func onlyArchivesWithoutATeamKeyNeedTheXcodeAccount() {
        let workflow = Workflow(
            project: "Demo.xcodeproj", xcode: "27.2", teamID: "TEAM",
            actions: [WorkflowAction(scheme: "Demo", platform: .iOS, export: .appStoreConnect), .test(scheme: "Tests", platform: .iOS)])
        func needs(_ action: WorkflowAction, teamKey: Bool) -> Bool {
            SchedulerLoop.queuedJob(
                id: UUID(), buildID: UUID(), createdAt: Self.start, action: action, workflow: workflow, pinned: nil,
                teamKey: teamKey
            ).needsXcodeAccount
        }
        #expect(needs(workflow.actions[0], teamKey: false))
        #expect(!needs(workflow.actions[0], teamKey: true))
        #expect(!needs(workflow.actions[1], teamKey: false), "a test signs with the key when there is one, but needs none")
    }

    @Test func aJobNeedingACapabilityWaitsForAnUpdatedWorker() throws {
        let queued = job(capabilities: [WorkerCapability.testActions])
        let old = machine("Old", capabilities: [])
        let plan = Scheduler.plan(jobs: [queued], machines: [old], minFreeDiskGB: 20)
        #expect(plan.assignments.isEmpty)
        let reasons = try #require(plan.waiting[queued.id])
        #expect(reasons == ["Old": [.workerOutdated]])
        #expect(Scheduler.queueNote(reasons) == "Old: update the worker (run the install command again)")
        let updated = machine("New")
        #expect(Scheduler.plan(jobs: [queued], machines: [old, updated], minFreeDiskGB: 20).assignments
            == [Assignment(jobID: queued.id, machineID: updated.id)])
        // Jobs that need nothing still go to old workers.
        #expect(Scheduler.plan(jobs: [job()], machines: [old], minFreeDiskGB: 20).assignments.count == 1)
    }

    @Test func aSimulatorTestNeedsARuntimeOfItsPlatform() throws {
        let queued = job(simulator: .iOS)
        let vision = machine("Vision", simulatorRuntimes: ["visionOS 27.1"])
        let phone = machine("Phone", performanceCores: 1, simulatorRuntimes: ["iOS 27.2", "visionOS 27.1"])
        let plan = Scheduler.plan(jobs: [queued], machines: [vision, phone], minFreeDiskGB: 20)
        #expect(plan.assignments == [Assignment(jobID: queued.id, machineID: phone.id)])

        let waiting = Scheduler.plan(jobs: [queued], machines: [vision], minFreeDiskGB: 20)
        #expect(waiting.waiting[queued.id] == ["Vision": [.simulatorMissing("iOS")]])
        #expect(Scheduler.queueNote(try #require(waiting.waiting[queued.id])) == "Vision: no iOS simulator")
        // Archives and macOS tests need none.
        #expect(Scheduler.plan(jobs: [job()], machines: [vision], minFreeDiskGB: 20).assignments.count == 1)
    }

    @Test func prefersIdleThenCoresThenDiskThenAC() {
        // Every machine has one slot and one running job except where noted; each differs from `base` in one field.
        let base = machine("base", runningJobs: 1)
        let ac = machine("ac", runningJobs: 1, onACPower: true)
        let disk = machine("disk", runningJobs: 1, freeDiskGB: 200)
        let cores = machine("cores", runningJobs: 1, performanceCores: 10)
        let idle = machine("idle", runningJobs: 0)
        let jobs = (0..<5).map { job(TimeInterval($0)) }
        let plan = Scheduler.plan(jobs: jobs.reversed(), machines: [base, ac, disk, cores, idle], minFreeDiskGB: 20)
        #expect(plan.assignments == zip(jobs, [idle, cores, disk, ac, base]).map {
            Assignment(jobID: $0.id, machineID: $1.id)
        })
        #expect(plan.waiting.isEmpty)
    }

    @Test func xcodeMissingIsReported() throws {
        let queued = job(xcode: "27.3")
        let plan = Scheduler.plan(jobs: [queued], machines: [machine("MacBook Pro")], minFreeDiskGB: 20)
        #expect(plan.assignments.isEmpty)
        let reasons = try #require(plan.waiting[queued.id])
        #expect(reasons == ["MacBook Pro": [.xcodeMissing("27.3")]])
        #expect(Scheduler.queueNote(reasons).contains("MacBook Pro: Xcode 27.3 not installed"))
    }

    /// Which Mac a job for 27.2 gets, or why each waits: an update must not strand a workflow, nor move a build to a
    /// newer Xcode while a Mac that has the one it asks for can take it.
    @Test(arguments: [
        // Nobody has it any more: the nearest newer one, not the newest, even on a better Mac.
        ([("a", ["28.0"], .up), ("b", ["27.3", "28.0"], .up), ("c", ["27.1"], .up)], "b"),
        // A Mac that has it is busy, or silent only for a moment (it updates its worker): the job waits for it.
        ([("a", ["27.3"], .up), ("b", ["27.2"], .busy)], nil),
        ([("a", ["27.3"], .up), ("b", ["27.2"], .justGone)], nil),
        // One that is off, paused or full does not hold the job up.
        ([("a", ["27.3"], .up), ("b", ["27.2"], .offline)], "a"),
        ([("a", ["27.3"], .up), ("b", ["27.2"], .paused)], "a"),
        ([("a", ["27.3"], .up), ("b", ["27.2"], .full)], "a"),
        // The nearest newer is on a busy Mac: wait for that rather than jump to the next major.
        ([("a", ["28.0"], .up), ("b", ["27.3"], .busy)], nil),
        // Never an older one.
        ([("a", ["27.1"], .up)], nil),
    ] as [([(String, [String], MacState)], String?)])
    func aJobGetsItsXcodeElseTheNearestNewer(macs: [(String, [String], MacState)], expected: String?) {
        let machines = macs.map { name, xcodes, state in
            machine(
                name, isOnline: state != .offline && state != .justGone, freeSlots: state == .busy ? 0 : 1,
                runningJobs: state == .busy ? 1 : 0, xcodeVersions: xcodes, freeDiskGB: state == .full ? 5 : 100,
                paused: state == .paused, recentlySeen: state != .offline)
        }
        let plan = Scheduler.plan(jobs: [job(xcode: "27.2")], machines: machines, minFreeDiskGB: 20)
        #expect(plan.assignments.first.flatMap { assigned in machines.first { $0.id == assigned.machineID }?.name } == expected)
    }

    enum MacState: Sendable { case up, busy, justGone, offline, paused, full }

    @Test func aPinnedJobCountsOnlyItsMacsXcodes() {
        let pinned = machine("Max", xcodeVersions: ["27.3"])
        let plan = Scheduler.plan(
            jobs: [job(xcode: "27.2", pinned: pinned.id)], machines: [machine("Mini", xcodeVersions: ["27.2"]), pinned],
            minFreeDiskGB: 20)
        #expect(plan.assignments.map(\.machineID) == [pinned.id])
    }

    /// The App Store updated Xcode on a VM Mac: its worker makes the image, and what waits for it says so.
    @Test func aJobWaitsForTheImageBeingBuiltWithItsXcode() throws {
        func max(_ state: String, images: [String] = ["27.2"], freeSlots: Int = 1, error: String? = nil) -> MachineSnapshot {
            machine(
                "Max", freeSlots: freeSlots, xcodeVersions: images, vm: true,
                imageBuild: VMImageBuildInfo(state: state, xcode: "27.3", error: error))
        }
        func note(_ xcode: String, _ machines: [MachineSnapshot]) throws -> String? {
            let queued = job(xcode: xcode)
            return Scheduler.plan(jobs: [queued], machines: machines, minFreeDiskGB: 20).waiting[queued.id].map(Scheduler.queueNote)
        }
        #expect(try note("27.3", [max("building")]) == "Max: building its VM image with Xcode 27.3")
        #expect(try note("27.3", [max("waiting")])
            == "Max: about to build its VM image with Xcode 27.3 (waits for a free VM)")
        // The build holds the only slot, so it is not merely busy, and says so once.
        #expect(try note("27.3", [max("building", freeSlots: 0)]) == "Max: building its VM image with Xcode 27.3")
        #expect(try note("27.2", [max("building", freeSlots: 0)]) == "Max: building its VM image with Xcode 27.3")
        // The image on its way beats a newer Xcode at hand; one that failed does not.
        let newer = machine("Mini", xcodeVersions: ["28.0"])
        #expect(try note("27.3", [max("building"), newer])
            == "Max: building its VM image with Xcode 27.3; Mini: Xcode 27.3 not installed")
        #expect(try note("27.3", [max("failed", error: "no space"), newer]) == nil)
        #expect(try note("27.3", [max("failed", error: "no space")])
            == "Max: could not build its VM image with Xcode 27.3: no space")
        // Meanwhile a job for the old Xcode builds with the image that is there.
        #expect(try note("27.2", [max("building")]) == nil)
        #expect(HangarServerApp.passingReasons(.preparingVMImage(xcode: "27.3", state: "building")))
        #expect(!HangarServerApp.passingReasons(.vmImageFailed(xcode: "27.3", error: "no space")))
    }

    static let license = XcodeProblem(state: XcodeProblem.license, detail: "needs its license accepted by an administrator", command: "sudo x")
    static let preparing = XcodeProblem(state: XcodeProblem.preparing, detail: "is being prepared")

    /// A Mac that builds on itself, with one Xcode, as `SchedulerLoop.snapshot` sees it.
    func localMac(_ name: String, _ xcode: String, problem: XcodeProblem? = nil) -> MachineSnapshot {
        SchedulerLoop.snapshot(
            Machine(
                id: UUID(), name: name, maxConcurrentJobs: 1, lastSeenAt: Self.start, report: MachineReport(
                    macOSVersion: "26.6", xcodes: [InstalledXcode(version: xcode, build: "A", path: "/x", problem: problem)],
                    chip: "M4", performanceCores: 10, memoryGB: 32, freeDiskGB: 300, onACPower: true, tools: [:],
                    canSignWithoutPrompt: true, runningJobIDs: []),
                createdAt: Self.start),
            runningJobs: 0, now: Self.start)
    }

    /// After an update the job goes to a Mac that can build it, or waits with the command to run; it does not fail.
    @Test func anXcodeThatCannotBeUsedYetGetsNoJob() throws {
        func plan(_ machines: MachineSnapshot...) -> (String?, String?) {
            let queued = job(xcode: "27.4")
            let plan = Scheduler.plan(jobs: [queued], machines: machines, minFreeDiskGB: 20)
            let mac = plan.assignments.first.flatMap { assigned in machines.first { $0.id == assigned.machineID }?.name }
            return (mac, plan.waiting[queued.id].map(Scheduler.queueNote))
        }
        #expect(plan(localMac("a", "27.4", problem: Self.license))
            == (nil, "a: Xcode 27.4 needs its license accepted by an administrator: run `sudo x` there"))
        #expect(plan(localMac("a", "27.4", problem: Self.license), localMac("b", "27.4")).0 == "b")
        // What needs the owner does not hold a job up when a newer Xcode is at hand; what is nearly ready does.
        #expect(plan(localMac("a", "27.4", problem: Self.license), localMac("b", "28.0")).0 == "b")
        #expect(plan(localMac("a", "27.4", problem: Self.preparing), localMac("b", "28.0")).0 == nil)
    }

    /// It is unproven that builds or exports need the first launch, and an unanswered question proves nothing at all.
    @Test(arguments: [XcodeProblem.firstLaunch, XcodeProblem.unknown, "of a newer worker"])
    func aWarningAboutAnXcodeKeepsNoJobAway(state: String) {
        let problem = XcodeProblem(state: state, detail: "may not be ready", command: "sudo x")
        #expect(Scheduler.ineligibility(of: job(xcode: "27.4"), on: localMac("a", "27.4", problem: problem), minFreeDiskGB: 20).isEmpty)
        var mini = machine("Mini", freeSlots: 2, xcodeVersions: ["27.4"], vm: true)
        mini.hostXcodes = [InstalledXcode(version: "27.4", build: "A", path: "/x", problem: problem)]
        var archive = job(xcode: "27.4")
        archive.exportsArchive = true
        #expect(Scheduler.ineligibility(of: archive, on: mini, minFreeDiskGB: 20).isEmpty)
    }

    /// The VM has the Xcode, but the export runs on the Mac: it must not fail there after the whole archive.
    @Test func aVMMacWhoseOwnXcodeCannotExportTakesOnlyTests() throws {
        var mini = machine("Mini", freeSlots: 2, xcodeVersions: ["27.4"], simulatorRuntimes: ["iOS 27.4"], vm: true)
        mini.hostXcodes = [InstalledXcode(version: "27.4", build: "A", path: "/x", problem: Self.license)]
        var archive = job(xcode: "27.4")
        archive.exportsArchive = true
        let test = job(1, xcode: "27.4", simulator: .iOS)
        let plan = Scheduler.plan(jobs: [archive, test], machines: [mini], minFreeDiskGB: 20)
        #expect(plan.assignments.map(\.jobID) == [test.id])
        #expect(plan.waiting[archive.id].map(Scheduler.queueNote)
            == "Mini: Xcode 27.4, which exports the archive, needs its license accepted by an administrator: run `sudo x` there")
        // An older worker does not say what its Mac's Xcodes lack.
        mini.hostXcodes[0].problem = nil
        #expect(Scheduler.ineligibility(of: archive, on: mini, minFreeDiskGB: 20).isEmpty)
    }

    /// A slot the image build holds, or waits for, is not a job's.
    @Test func slotsTheWorkerHoldsTakeNoJobs() {
        var vm = VMReport(
            slots: 2, configuredSlots: 2, freeSlots: 1, storageFreeGB: 150, networkFilter: true, images: [Self.image], heldSlots: 1)
        #expect(vmMachine(vm, runningJobs: 0).freeSlots == 1)
        #expect(vmMachine(vm, runningJobs: 1).freeSlots == 0)
        // The very first image: nothing for the owner to do.
        vm = VMReport(
            slots: 0, configuredSlots: 2, freeSlots: 0, storageFreeGB: 150, networkFilter: true, problem: "no image",
            imageBuild: VMImageBuildInfo(state: "building", xcode: "27.3"))
        #expect(Scheduler.ineligibility(of: job(), on: vmMachine(vm), minFreeDiskGB: 20)
            == [.preparingVMImage(xcode: "27.3", state: "building")])
    }

    /// The simulators are those of the image the job gets, not of any on the Mac.
    @Test func aFallbackImageWithoutTheSimulatorDoesNotTakeTheTest() {
        let mini = vmMachine(VMReport(
            slots: 1, configuredSlots: 1, freeSlots: 1, storageFreeGB: 150, networkFilter: true, images: [
                VMImageInfo(name: "xcode-27.3", macOS: "26.6", xcode: "27.3"),
                VMImageInfo(name: "xcode-26.4", macOS: "26.6", xcode: "26.4", simulatorRuntimes: ["iOS 26.4"]),
            ]))
        #expect(Scheduler.ineligibility(of: job(xcode: "27.2", simulator: .iOS), on: mini, minFreeDiskGB: 20)
            == [.simulatorMissing("iOS")])
    }

    @Test func pinnedJobWaitsForItsMachine() {
        let pinnedMachine = machine("Mac mini", freeSlots: 0, runningJobs: 1)
        let other = machine("MacBook Pro")
        let queued = job(pinned: pinnedMachine.id)
        let plan = Scheduler.plan(jobs: [queued], machines: [other, pinnedMachine], minFreeDiskGB: 20)
        #expect(plan.assignments.isEmpty)
        // Only its own Mac is weighed, and busy is no note: the job is simply next on it.
        #expect(plan.waiting[queued.id] == ["Mac mini": [.busy]])
        #expect(Scheduler.queueNote(pinned: true, plan.waiting[queued.id]!) == nil)
        #expect(Scheduler.queueNote(pinned: true, ["Mac mini": [.paused, .busy]]) == nil)
        // What only its owner can fix is said.
        #expect(Scheduler.queueNote(pinned: true, ["Mac mini": [.offline]]) == "Mac mini: offline")
        // Its Mac removed: no other Mac is weighed, and the note says why nothing takes it.
        let orphan = job(pinned: UUID())
        let orphaned = Scheduler.plan(jobs: [orphan], machines: [other], minFreeDiskGB: 20)
        #expect(orphaned.assignments.isEmpty && orphaned.waiting[orphan.id] == [:])
        #expect(Scheduler.queueNote(pinned: true, [:]) == "the Mac this build was deployed to was removed")

        let free = machine("Mac mini")
        let pinnedToFree = job(pinned: free.id)
        let assigned = Scheduler.plan(jobs: [pinnedToFree], machines: [other, free], minFreeDiskGB: 20)
        #expect(assigned.assignments == [Assignment(jobID: pinnedToFree.id, machineID: free.id)])
    }

    @Test func oneSlotPerMachineByDefault() {
        let only = machine("MacBook Pro")
        let first = job(0)
        let second = job(1)
        let plan = Scheduler.plan(jobs: [second, first], machines: [only], minFreeDiskGB: 20)
        #expect(plan.assignments == [Assignment(jobID: first.id, machineID: only.id)])
        #expect(plan.waiting == [second.id: ["MacBook Pro": [.busy]]])
    }

    @Test func secondJobGoesToSecondMachine() {
        let strong = machine("Mac Studio", performanceCores: 16)
        let weak = machine("Mac mini", performanceCores: 4)
        let first = job(0)
        let second = job(1)
        let plan = Scheduler.plan(jobs: [first, second], machines: [weak, strong], minFreeDiskGB: 20)
        #expect(plan.assignments == [
            Assignment(jobID: first.id, machineID: strong.id), Assignment(jobID: second.id, machineID: weak.id),
        ])
        #expect(plan.waiting.isEmpty)
    }

    @Test func lowDiskAndMissingToolAccumulate() throws {
        let poor = machine("MacBook Pro", freeDiskGB: 12, canSign: false)
        let offline = machine("Mac mini", isOnline: false)
        let queued = job(tools: ["xcodegen", "git", "swiftlint"])
        let plan = Scheduler.plan(jobs: [queued], machines: [poor, offline], minFreeDiskGB: 20)
        #expect(plan.assignments.isEmpty)
        let reasons = try #require(plan.waiting[queued.id])
        #expect(reasons == [
            "MacBook Pro": [
                .lowDisk(freeGB: 12, minimumGB: 20), .toolMissing("xcodegen"), .toolMissing("swiftlint"), .cannotSign,
            ],
            "Mac mini": [.offline],
        ])
        #expect(
            Scheduler.queueNote(reasons) == "Mac mini: offline; MacBook Pro: only 12 GB free (needs 20 GB), "
                + "xcodegen not installed, swiftlint not installed, cannot sign without a prompt")
        #expect(Ineligibility.lowDisk(freeGB: 12.5, minimumGB: 20).description == "only 12.5 GB free (needs 20 GB)")
    }

    @Test func noMachinesNote() {
        let queued = job()
        let plan = Scheduler.plan(jobs: [queued], machines: [], minFreeDiskGB: 20)
        #expect(plan.waiting == [queued.id: [:]])
        #expect(Scheduler.queueNote([:]) == "no machines registered")
    }
}
