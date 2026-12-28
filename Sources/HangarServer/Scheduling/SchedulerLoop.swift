import Foundation
import HangarCore
import Logging

public struct SchedulerConfig: Sendable {
    public var minFreeDiskGB: Double
    /// A machine silent this long loses its assigned and running jobs.
    public var machineTimeout: TimeInterval
    /// An assigned job not started this long goes back to the queue.
    public var assignmentTimeout: TimeInterval
    public var tickInterval: Duration
    /// Ticks further apart than this (or a clock that went back) mean the server was not running meanwhile: stopped,
    /// upgrading or asleep. Machines then get a whole `machineTimeout` to report again before they count as lost.
    public var resumeGap: TimeInterval
    /// How long a silent machine still counts as having its Xcode: a job for a version only it has waits this long
    /// before it is built with a newer one elsewhere. Longer than a worker update or a Mac's restart.
    public var xcodeGrace: TimeInterval

    public init(
        minFreeDiskGB: Double = 20, machineTimeout: TimeInterval = 120, assignmentTimeout: TimeInterval = 60,
        tickInterval: Duration = .seconds(2), resumeGap: TimeInterval = 30,
        xcodeGrace: TimeInterval = 600
    ) {
        self.xcodeGrace = xcodeGrace
        self.minFreeDiskGB = minFreeDiskGB
        self.machineTimeout = machineTimeout
        self.assignmentTimeout = assignmentTimeout
        self.tickInterval = tickInterval
        self.resumeGap = resumeGap
    }
}

/// Assigns queued jobs to machines, fails jobs of machines that stopped reporting and requeues
/// assignments nobody picked up. Every change is published on the event bus.
public actor SchedulerLoop {
    let builds: BuildRepository
    let machines: MachineRepository
    let events: EventBus
    let config: SchedulerConfig
    let clock: any Clock<Duration>
    let now: @Sendable () -> Date
    /// Whether the App Store Connect key a build of this app gets is a team key (it has an issuer ID).
    let teamKey: @Sendable (_ appID: UUID) -> Bool
    /// Why a VM archive cannot sign with the server's identity right now; nil when it can.
    let signingProblem: @Sendable () -> String?
    /// Why the server's Developer ID identity cannot sign an export of this team (nil: of any); nil when it can.
    let developerIDProblem: @Sendable (_ teamID: String?) -> String?
    private let logger = Logger(label: "app.hangar.server.scheduler")
    private let wakes: AsyncStream<Void>
    private let wake: AsyncStream<Void>.Continuation
    private var lastTickAt: Date?
    /// Since when the server has been ticking without a gap: a machine silent only since then is not lost yet.
    private(set) var listeningSince: Date?

    public init(
        builds: BuildRepository, machines: MachineRepository, events: EventBus, config: SchedulerConfig = .init(),
        clock: any Clock<Duration> = ContinuousClock(), now: @escaping @Sendable () -> Date = Date.init,
        teamKey: @escaping @Sendable (_ appID: UUID) -> Bool = { _ in true },
        signingProblem: @escaping @Sendable () -> String? = { nil },
        developerIDProblem: @escaping @Sendable (_ teamID: String?) -> String? = { _ in nil }
    ) {
        self.developerIDProblem = developerIDProblem
        self.teamKey = teamKey
        self.signingProblem = signingProblem
        self.builds = builds
        self.machines = machines
        self.events = events
        self.config = config
        self.clock = clock
        self.now = now
        // Newest(1): pokes arriving during a tick collapse into one extra tick instead of being lost.
        (wakes, wake) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    }

    /// Asks for a tick now (e.g. after a deploy or a worker report) instead of at the next interval.
    public nonisolated func poke() { wake.yield() }

    /// Ticks immediately, then on every `tickInterval` and every poke, until the task is cancelled.
    public func run() async {
        let timer = Task { [clock, config, wake] in
            while true {
                do { try await clock.sleep(for: config.tickInterval) } catch { return }
                wake.yield()
            }
        }
        defer { timer.cancel() }
        await tickLogged()
        for await _ in wakes { await tickLogged() }
    }

    /// No suspension points inside, so ticks never interleave on the actor; `assign`'s conditional
    /// update still guards against any other writer.
    public func tick() async throws {
        let now = now()
        let resumed = lastTickAt.map { now < $0 || now.timeIntervalSince($0) > config.resumeGap } ?? true
        if resumed { listeningSince = now }
        lastTickAt = now
        let all = try machines.all()
        let byID = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
        // Worker loss before requeue: a lost machine's assigned job fails rather than going back to the queue.
        try failJobsOfLostMachines(byID, now: now)
        try requeueStaleAssignments(byID, now: now)
        try assignQueuedJobs(all, now: now)
    }

    private func tickLogged() async {
        do { try await tick() } catch { logger.error("scheduler tick failed: \(error)") }
    }

    /// Silent for `machineTimeout` while the server listened: workers back off to a heartbeat a minute while it is
    /// away, so a restart or a sleep longer than the timeout must not fail every build in flight.
    private func failJobsOfLostMachines(_ machines: [UUID: Machine], now: Date) throws {
        for job in try builds.jobs(status: [.assigned, .running]) {
            guard let machineID = job.machineID else { continue }
            let machine = machines[machineID]
            if let machine, let listeningSince,
                now.timeIntervalSince(max(machine.lastSeenAt ?? .distantPast, listeningSince)) <= config.machineTimeout
            {
                continue
            }
            let name = machine?.name ?? machineID.uuidString
            // Conditional: a job that finished meanwhile keeps its result.
            guard try builds.transitionJob(
                id: job.id, from: [.assigned, .running], to: .failed, at: now,
                failureReason: "worker lost: \(name) stopped reporting")
            else { continue }
            try publishChange(jobID: job.id, buildID: job.buildID)
        }
    }

    /// A job its machine never picked up goes back to the queue after `assignmentTimeout`. One it was handed stays
    /// while the machine's reports list it: a VM job is `assigned` through the slot wait and the boot, minutes. It
    /// goes back only once a report made after the hand-out leaves it out (the worker restarted, or the response was
    /// lost on the way).
    private func requeueStaleAssignments(_ machines: [UUID: Machine], now: Date) throws {
        for job in try builds.jobs(status: [.assigned]) {
            guard let assignedAt = job.assignedAt, now.timeIntervalSince(assignedAt) > config.assignmentTimeout,
                let machineID = job.machineID, let machine = machines[machineID], machine.isOnline(now: now)
            else { continue }
            if let dispatchedAt = try builds.dispatchedAt(jobID: job.id) {
                guard let seen = machine.lastSeenAt, seen.timeIntervalSince(dispatchedAt) > Self.reportLag,
                    machine.report?.runningJobIDs.contains(job.id) != true
                else { continue }
            }
            guard try builds.unassign(jobID: job.id) else { continue }
            try publishChange(jobID: job.id, buildID: job.buildID)
        }
    }

    /// How long a worker may take to put together a report it then sends: a report that arrives sooner after a
    /// hand-out may have been made before the worker had the job.
    static let reportLag: TimeInterval = 15

    private func assignQueuedJobs(_ machines: [Machine], now: Date) throws {
        let running = try Self.runningCounts(builds)
        let snapshots = machines.map { machine in
            Self.snapshot(
                machine, runningJobs: running[machine.id] ?? 0, now: now, grace: config.xcodeGrace, listeningSince: listeningSince)
        }

        let queued = try builds.jobs(status: [.queued])
        let signingProblem = queued.isEmpty ? nil : signingProblem()
        var requirements: [UUID: (workflow: Workflow?, pinned: UUID?, teamKey: Bool)] = [:]
        var candidates: [QueuedJob] = []
        for job in queued {
            if requirements[job.buildID] == nil {
                let build = try builds.build(id: job.buildID)
                requirements[job.buildID] = (
                    try builds.workflow(buildID: job.buildID), build?.pinnedMachineID, build.map { teamKey($0.appID) } ?? true
                )
            }
            guard let (workflow, buildPin, teamKey) = requirements[job.buildID], let workflow else {
                // Only builds inserted before workflows were stored lack one; they can never be matched.
                if try builds.transitionJob(
                    id: job.id, from: [.queued], to: .failed, at: now, failureReason: "build has no stored workflow")
                {
                    try publishChange(jobID: job.id, buildID: job.buildID)
                }
                continue
            }
            candidates.append(
                Self.queuedJob(
                    id: job.id, buildID: job.buildID, createdAt: job.createdAt, action: job.action, workflow: workflow,
                    // A pinned build's queued jobs carry their Mac (builds from before that only the build does).
                    pinned: job.machineID ?? buildPin, teamKey: teamKey, signingProblem: signingProblem,
                    developerIDProblem: developerIDProblem))
        }

        let plan = Scheduler.plan(jobs: candidates, machines: snapshots, minFreeDiskGB: config.minFreeDiskGB)
        let byID = Dictionary(uniqueKeysWithValues: queued.map { ($0.id, $0) })
        for assignment in plan.assignments {
            guard let job = byID[assignment.jobID],
                try builds.assign(jobID: job.id, to: assignment.machineID, at: now)
            else { continue }
            if job.queueNote != nil { try builds.setQueueNote(jobID: job.id, note: nil) }
            try publishChange(jobID: job.id, buildID: job.buildID)
        }
        let pinned = Set(candidates.filter { $0.pinnedMachineID != nil }.map(\.id))
        for (jobID, reasons) in plan.waiting {
            let note = Scheduler.queueNote(pinned: pinned.contains(jobID), reasons)
            guard let job = byID[jobID], job.queueNote != note else { continue }
            try builds.setQueueNote(jobID: jobID, note: note)
            if let updated = try builds.job(id: jobID) { events.publish(.server(.job(updated))) }
        }
    }

    /// Publishes the job and its build, re-deriving the build's status first.
    private func publishChange(jobID: UUID, buildID: UUID) throws {
        if let job = try builds.job(id: jobID) { events.publish(.server(.job(job))) }
        events.publish(.server(.build(try builds.refreshBuildStatus(buildID: buildID))))
    }

    /// The job as the scheduler judges it: what its action needs of a machine. Shared with the deploy dry run.
    /// `teamKey`: the server's App Store Connect key has an issuer ID. `signingProblem`: why the server's signing
    /// identity is not usable (it matters to archives only). `developerIDProblem`: why the server's Developer ID
    /// identity cannot sign for the workflow's team; asked only for an export the key cannot sign by itself. Without a
    /// team key the Mac's Xcode account may sign, so nothing is said.
    static func queuedJob(
        id: UUID, buildID: UUID, createdAt: Date, action: WorkflowAction, workflow: Workflow, pinned: UUID?,
        teamKey: Bool, signingProblem: String? = nil, developerIDProblem: (_ teamID: String?) -> String? = { _ in nil }
    ) -> QueuedJob {
        let asksForDeveloperID = action.kind == .archive && action.export == .developerID && teamKey
        return QueuedJob(
            id: id, buildID: buildID, createdAt: createdAt, xcode: workflow.xcode, tools: workflow.tools,
            pinnedMachineID: pinned,
            simulatorPlatform: action.kind == .test && action.platform != .macOS ? action.platform : nil,
            requiredCapabilities: workflow.needsCapabilities(for: action),
            needsXcodeAccount: action.kind == .archive && !teamKey,
            signingProblem: action.kind == .archive ? signingProblem : nil,
            signsOnHost: action.kind == .archive || action.platform == .macOS,
            developerIDProblem: asksForDeveloperID ? developerIDProblem(workflow.teamID) : nil, teamID: workflow.teamID,
            exportsArchive: action.kind == .archive)
    }

    /// Machine id → its assigned and running jobs, as a tick counts them.
    static func runningCounts(_ builds: BuildRepository) throws -> [UUID: Int] {
        let active = try builds.jobs(status: [.assigned, .running]).compactMap(\.machineID)
        return Dictionary(grouping: active, by: { $0 }).mapValues(\.count)
    }

    /// Why a machine that reports `vm` gets no jobs until the owner allows VM builds on it.
    static let vmBuildsNotAllowed = "the owner has not allowed VM builds on this Mac (Machines › Allow VM Builds)"

    /// Machines without a report are offline for scheduling. A machine that reports `vm` runs every job in a VM and is
    /// judged by it: its ready slots, its images' Xcode versions and simulator runtimes, its VM storage, no Xcode
    /// account (the guest has none) and the server's signing identity, whatever the host has or its keychain can do.
    ///
    /// One silent for less than `grace` is `recentlySeen`. `listeningSince`: as for lost machines, the server's own
    /// absence is not the machine's silence.
    static func snapshot(
        _ machine: Machine, runningJobs: Int, now: Date, grace: TimeInterval, listeningSince: Date? = nil
    ) -> MachineSnapshot {
        var snapshot = snapshot(machine, runningJobs: runningJobs, now: now)
        let seen = max(machine.lastSeenAt ?? .distantPast, listeningSince ?? .distantPast)
        snapshot.recentlySeen = machine.report != nil && now.timeIntervalSince(seen) <= grace
        return snapshot
    }

    static func snapshot(_ machine: Machine, runningJobs: Int, now: Date) -> MachineSnapshot {
        let freeSlots = max(0, machine.maxConcurrentJobs - runningJobs)
        guard let report = machine.report else {
            return MachineSnapshot(
                id: machine.id, name: machine.name, isOnline: false, freeSlots: freeSlots, runningJobs: runningJobs,
                xcodeVersions: [], tools: [], freeDiskGB: 0, performanceCores: 0, onACPower: false, canSign: false,
                paused: machine.paused)
        }
        if let vm = report.vm {
            let imageComing = vm.imageBuild?.isComing == true && vm.images.isEmpty
            return MachineSnapshot(
                id: machine.id, name: machine.name, isOnline: machine.isOnline(now: now),
                freeSlots: max(0, vm.slots - runningJobs - vm.heldSlots), runningJobs: runningJobs, xcodeVersions: vm.xcodeVersions,
                tools: [], freeDiskGB: vm.storageFreeGB, performanceCores: report.performanceCores,
                onACPower: report.onACPower, canSign: true,
                simulatorRuntimes: Array(Set(vm.images.flatMap(\.simulatorRuntimes))).sorted(),
                capabilities: Set(report.capabilities), paused: machine.paused, vm: true,
                vmNotReady: machine.vmBuilds
                    // The worker is making its first image: jobs wait for that, not for the owner.
                    ? (vm.slots > 0 || imageComing ? nil : (vm.problem ?? "no VM slot is ready")) : Self.vmBuildsNotAllowed,
                vmOwnIdentity: vm.ownIdentity, developerIDIdentities: report.developerIDIdentities,
                simulatorRuntimesByXcode: Dictionary(
                    vm.images.compactMap { image in image.xcode.map { ($0, image.simulatorRuntimes) } },
                    uniquingKeysWith: { first, _ in first }),
                imageBuild: vm.imageBuild, hostXcodes: report.xcodes, jobMinimumFreeGB: vm.jobMinimumFreeGB,
                jobReserveGB: vm.jobReserveGB ?? 0)
        }
        return MachineSnapshot(
            id: machine.id, name: machine.name, isOnline: machine.isOnline(now: now), freeSlots: freeSlots,
            runningJobs: runningJobs, xcodeVersions: report.usableXcodeVersions, tools: Set(report.tools.keys),
            freeDiskGB: report.freeDiskGB, performanceCores: report.performanceCores, onACPower: report.onACPower,
            canSign: report.canSignWithoutPrompt, simulatorRuntimes: report.simulatorRuntimes,
            capabilities: Set(report.capabilities), paused: machine.paused,
            developerIDIdentities: report.developerIDIdentities, hostXcodes: report.xcodes)
    }
}
