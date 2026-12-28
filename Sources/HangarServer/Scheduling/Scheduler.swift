import Foundation
import HangarCore

/// A queued job as the scheduler sees it.
public struct QueuedJob: Sendable {
    public var id: UUID
    public var buildID: UUID
    public var createdAt: Date
    public var xcode: String
    public var tools: [String]
    public var pinnedMachineID: UUID?
    /// Set for a test on a simulator platform: the machine needs a runtime of it.
    public var simulatorPlatform: Platform?
    /// `WorkerCapability` names the worker must report.
    public var requiredCapabilities: Set<String>
    /// An archive whose App Store Connect key has no issuer ID: xcodebuild then signs with the Xcode account on the
    /// machine, which a VM does not have.
    public var needsXcodeAccount: Bool
    /// An archive while the server has no usable signing identity: why (none yet, expired). A VM machine cannot take
    /// it unless its worker holds its own identity; a host machine signs with its own keychain and ignores it.
    public var signingProblem: String?
    /// The job signs with the machine's keychain on a host: an archive, or a macOS test (its code runs signed).
    /// A simulator test signs ad hoc and needs no identity.
    public var signsOnHost: Bool
    /// A Developer ID archive exported with a team key while the server has no certificate that can sign it: why. Only
    /// a machine with its own Developer ID certificate can take it then.
    public var developerIDProblem: String?
    /// The team the workflow names, which that certificate must be for; nil when it names none.
    public var teamID: String?
    /// An archive: a VM machine exports it with the Xcode of the Mac itself.
    public var exportsArchive: Bool

    public init(
        id: UUID, buildID: UUID, createdAt: Date, xcode: String, tools: [String], pinnedMachineID: UUID?,
        simulatorPlatform: Platform? = nil, requiredCapabilities: Set<String> = [], needsXcodeAccount: Bool = false,
        signingProblem: String? = nil, signsOnHost: Bool = true, developerIDProblem: String? = nil, teamID: String? = nil,
        exportsArchive: Bool = false
    ) {
        self.exportsArchive = exportsArchive
        self.developerIDProblem = developerIDProblem
        self.teamID = teamID
        self.signsOnHost = signsOnHost
        self.signingProblem = signingProblem
        self.simulatorPlatform = simulatorPlatform
        self.requiredCapabilities = requiredCapabilities
        self.needsXcodeAccount = needsXcodeAccount
        self.id = id
        self.buildID = buildID
        self.createdAt = createdAt
        self.xcode = xcode
        self.tools = tools
        self.pinnedMachineID = pinnedMachineID
    }
}

/// A machine as the scheduler sees it at the start of a tick.
public struct MachineSnapshot: Sendable {
    public var id: UUID
    public var name: String
    public var isOnline: Bool
    public var freeSlots: Int
    public var runningJobs: Int
    public var xcodeVersions: [String]
    public var tools: Set<String>
    public var freeDiskGB: Double
    public var performanceCores: Int
    public var onACPower: Bool
    public var canSign: Bool
    /// "iOS 27.2"…, as the machine reports them.
    public var simulatorRuntimes: [String]
    public var capabilities: Set<String>
    /// Builds are turned off on this Mac (`Machine.paused`).
    public var paused: Bool
    /// Every job on this Mac runs in a VM (`MachineReport.vm`): `freeSlots` counts its ready VM slots,
    /// `xcodeVersions` and `simulatorRuntimes` are its images', `freeDiskGB` is its VM storage's, and `tools` are not
    /// required (a `ci_post_clone.sh` installs what it needs).
    public var vm: Bool
    /// Why none of the Mac's VM slots is ready; set only for a VM machine that reports no ready slot.
    public var vmNotReady: String?
    /// The VM machine's worker holds its own signing identity (`VMReport.ownIdentity`), which overrides the server's.
    public var vmOwnIdentity: Bool
    /// The Developer ID identities in the Mac's own keychain (a VM Mac exports outside its VMs, so its host's count);
    /// nil when its worker does not report them.
    public var developerIDIdentities: [KeychainIdentity]?
    /// Offline, but heard from a moment ago: it probably restarts or updates, and comes back with what it had.
    public var recentlySeen: Bool
    /// A VM machine's simulator runtimes by the Xcode version of the image that has them; nil: `simulatorRuntimes`.
    public var simulatorRuntimesByXcode: [String: [String]]?
    /// The image a VM machine's worker makes for a new Xcode, or could not make.
    public var imageBuild: VMImageBuildInfo?
    /// The Xcodes on the Mac itself, with what is wrong with some: a local Mac builds with them, a VM Mac exports its
    /// archives with them. `xcodeVersions` of a local Mac leaves out those that are blocked.
    public var hostXcodes: [InstalledXcode]
    /// The free space its worker asks for before a job (`VMReport.jobMinimumFreeGB`); nil: the server's own minimum.
    public var jobMinimumFreeGB: Double?
    /// What every job already running may still take.
    public var jobReserveGB: Double

    public init(
        id: UUID, name: String, isOnline: Bool, freeSlots: Int, runningJobs: Int, xcodeVersions: [String],
        tools: Set<String>, freeDiskGB: Double, performanceCores: Int, onACPower: Bool, canSign: Bool,
        simulatorRuntimes: [String] = [], capabilities: Set<String> = [], paused: Bool = false,
        vm: Bool = false, vmNotReady: String? = nil, vmOwnIdentity: Bool = false,
        developerIDIdentities: [KeychainIdentity]? = nil, recentlySeen: Bool = false,
        simulatorRuntimesByXcode: [String: [String]]? = nil, imageBuild: VMImageBuildInfo? = nil,
        hostXcodes: [InstalledXcode] = [], jobMinimumFreeGB: Double? = nil, jobReserveGB: Double = 0
    ) {
        self.hostXcodes = hostXcodes
        self.jobMinimumFreeGB = jobMinimumFreeGB
        self.jobReserveGB = jobReserveGB
        self.recentlySeen = recentlySeen
        self.simulatorRuntimesByXcode = simulatorRuntimesByXcode
        self.imageBuild = imageBuild
        self.developerIDIdentities = developerIDIdentities
        self.vmOwnIdentity = vmOwnIdentity
        self.vm = vm
        self.vmNotReady = vmNotReady
        self.paused = paused
        self.simulatorRuntimes = simulatorRuntimes
        self.capabilities = capabilities
        self.id = id
        self.name = name
        self.isOnline = isOnline
        self.freeSlots = freeSlots
        self.runningJobs = runningJobs
        self.xcodeVersions = xcodeVersions
        self.tools = tools
        self.freeDiskGB = freeDiskGB
        self.performanceCores = performanceCores
        self.onACPower = onACPower
        self.canSign = canSign
    }

    /// What a job without a free slot waits for when the worker itself holds one; nil when only jobs hold them.
    var slotTakenByImageBuild: Ineligibility? {
        guard let imageBuild, imageBuild.state != VMImageBuildInfo.failed else { return nil }
        return .preparingVMImage(xcode: imageBuild.xcode, state: imageBuild.state)
    }

    /// Why this machine has no Xcode for a job asking for `requested`: an image that would do is on its way, could not
    /// be made, or there is none.
    func missingXcode(_ requested: String) -> Ineligibility {
        if let imageBuild, XcodeVersion.pick([imageBuild.xcode], requested: requested) != nil {
            if imageBuild.isComing { return .preparingVMImage(xcode: imageBuild.xcode, state: imageBuild.state) }
            if imageBuild.state == VMImageBuildInfo.failed {
                return .vmImageFailed(xcode: imageBuild.xcode, error: imageBuild.error ?? "unknown error")
            }
        }
        if vm { return .noVMImage(requested) }
        return unusableHostXcode(requested) ?? .xcodeMissing(requested)
    }

    /// The Mac's own Xcode a job asking for `requested` would get, when that one cannot be used and no other can.
    private func unusableHostXcode(_ requested: String) -> Ineligibility? {
        // One that gets ready by itself is waited for before one that needs the owner is complained about.
        let waiting = hostXcodes.filter { $0.problem?.passes == true }
        let blocked = hostXcodes.filter(\.isBlocked)
        guard let xcode = XcodeVersion.pick(waiting, requested: requested) ?? XcodeVersion.pick(blocked, requested: requested),
            let problem = xcode.problem
        else { return nil }
        return .xcodeNotReady(version: xcode.version, problem: problem, exports: vm)
    }

    /// Why this VM machine could not export an archive built with `xcode`: that runs on the Mac itself, and would fail
    /// after the whole archive. A Mac without any Xcode that would do is left to the export, which waits for one.
    func exportProblem(_ xcode: String) -> Ineligibility? {
        guard vm, XcodeVersion.pick(hostXcodes.filter { !$0.isBlocked }, requested: xcode) == nil else { return nil }
        return unusableHostXcode(xcode)
    }

    /// An Xcode that matches is on its way here: an image being built, or the Mac's own being installed or prepared.
    func isGetting(_ matches: (String) -> Bool) -> Bool {
        if let imageBuild, imageBuild.isComing, matches(imageBuild.xcode) { return true }
        return !vm && hostXcodes.contains { $0.problem?.passes == true && matches($0.version) }
    }

    /// Free space a new job needs here, with `runningJobs` that may still grow beside it.
    func minimumFreeGB(server: Double) -> Double {
        jobMinimumFreeGB.map { $0 + jobReserveGB * Double(runningJobs) } ?? server
    }

    /// Whether the Mac can sign a Developer ID export of `teamID` (nil: of any team) by itself. One whose worker does
    /// not say counts as able, as before it was asked.
    func hasDeveloperID(teamID: String?) -> Bool {
        guard let developerIDIdentities else { return true }
        return developerIDIdentities.contains { teamID == nil || $0.teamID == teamID }
    }
}

/// Why a machine cannot take a job; `description` is UI/CLI copy.
public enum Ineligibility: Equatable, Sendable, CustomStringConvertible {
    case offline
    case busy
    case xcodeMissing(String)
    case lowDisk(freeGB: Double, minimumGB: Double)
    case toolMissing(String)
    case cannotSign
    case notPinned
    /// No simulator runtime of this platform ("iOS").
    case simulatorMissing(String)
    /// The worker lacks a capability the job needs: it predates the feature.
    case workerOutdated
    /// An archive with an individual App Store Connect key, on a VM Mac: a VM has no Xcode account to sign with.
    case needsTeamKey
    /// Its owner turned builds off on this Mac. Like busy, it passes: the job waits until the machine is resumed.
    case paused
    /// A VM machine with no VM slot ready, and why (the network filter is missing, no image yet…).
    case vmNotReady(String)
    /// A VM machine without an image of this Xcode version.
    case noVMImage(String)
    /// A VM machine that makes the image this job waits for, or whose last free slot making one takes.
    case preparingVMImage(xcode: String, state: String)
    /// A VM machine that could not make the image this job needs, and why.
    case vmImageFailed(xcode: String, error: String)
    /// The Mac's own Xcode cannot be used: it is being installed, or needs its license accepted. `exports`: a VM Mac,
    /// which needs it for the archive's export only.
    case xcodeNotReady(version: String, problem: XcodeProblem, exports: Bool)
    /// A VM archive while the server has no usable signing identity, and why ("… create or import one in Settings ›
    /// Signing").
    case noSigningIdentity(String)
    /// A Developer ID archive that neither the Mac's own certificate nor the server's can sign, and why.
    case noDeveloperID(String)

    public var description: String {
        switch self {
        case .offline: "offline"
        case .busy: "busy"
        case .paused: "builds paused"
        case .vmNotReady(let problem): "VM builds not ready: \(problem)"
        case .noVMImage(let version): "no VM image with Xcode \(version)"
        case .preparingVMImage(let version, VMImageBuildInfo.waiting):
            "about to build its VM image with Xcode \(version) (waits for a free VM)"
        case .preparingVMImage(let version, VMImageBuildInfo.savingStates):
            "finishing its VM image with Xcode \(version)"
        case .preparingVMImage(let version, _): "building its VM image with Xcode \(version)"
        case .vmImageFailed(let version, let error): "could not build its VM image with Xcode \(version): \(error)"
        case .xcodeNotReady(let version, let problem, let exports):
            "Xcode \(version)\(exports ? ", which exports the archive," : "") \(problem)"
        case .noSigningIdentity(let problem), .noDeveloperID(let problem): problem
        case .xcodeMissing(let version): "Xcode \(version) not installed"
        case .lowDisk(let free, let minimum): "only \(Self.gigabytes(free)) GB free (needs \(Self.gigabytes(minimum)) GB)"
        case .toolMissing(let tool): "\(tool) not installed"
        case .cannotSign: "cannot sign without a prompt"
        case .notPinned: "job is pinned to another machine"
        case .simulatorMissing(let platform): "no \(platform) simulator"
        case .workerOutdated: "update the worker (run the install command again)"
        case .needsTeamKey:
            "needs a team App Store Connect key (with an issuer ID): a VM has no Xcode account"
        }
    }

    /// "12" for 12.0, "12.5" for 12.5.
    private static func gigabytes(_ value: Double) -> String {
        value.rounded() == value ? String(Int(value)) : String(format: "%.1f", value)
    }
}

public struct Assignment: Equatable, Sendable {
    public var jobID: UUID
    public var machineID: UUID

    public init(jobID: UUID, machineID: UUID) {
        self.jobID = jobID
        self.machineID = machineID
    }
}

public struct SchedulerPlan: Equatable, Sendable {
    public var assignments: [Assignment]
    /// Job ID → machine name → why that machine cannot take it.
    public var waiting: [UUID: [String: [Ineligibility]]]

    public init(assignments: [Assignment], waiting: [UUID: [String: [Ineligibility]]]) {
        self.assignments = assignments
        self.waiting = waiting
    }
}

public enum Scheduler {
    /// Jobs FIFO by `createdAt`; each goes to the best eligible machine, ranked idle first, then by
    /// performance cores, free disk and AC power. A chosen machine loses a slot before the next job.
    public static func plan(jobs: [QueuedJob], machines: [MachineSnapshot], minFreeDiskGB: Double) -> SchedulerPlan {
        var machines = machines
        var plan = SchedulerPlan(assignments: [], waiting: [:])
        let ordered = jobs.sorted { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
        for job in ordered {
            var reasons: [String: [Ineligibility]] = [:]
            var eligible: [Int] = []
            // A pinned job belongs to its Mac: no other one is weighed, or named in why it waits.
            let verdicts = ineligibility(of: job, on: machines, minFreeDiskGB: minFreeDiskGB)
            for (index, machine) in machines.enumerated()
            where job.pinnedMachineID == nil || job.pinnedMachineID == machine.id {
                if verdicts[index].isEmpty { eligible.append(index) } else { reasons[machine.name] = verdicts[index] }
            }
            guard let best = eligible.min(by: { rank(machines[$0]) < rank(machines[$1]) }) else {
                plan.waiting[job.id] = reasons
                continue
            }
            plan.assignments.append(Assignment(jobID: job.id, machineID: machines[best].id))
            machines[best].freeSlots -= 1
            machines[best].runningJobs += 1
        }
        return plan
    }

    /// What a waiting job's queue note says, or nil when there is nothing to say: a pinned job whose Mac is only busy
    /// or paused is simply next on it (the build page shows that from the job's machine). A pinned job with no
    /// reasons lost its Mac.
    public static func queueNote(pinned: Bool, _ reasons: [String: [Ineligibility]]) -> String? {
        guard pinned else { return queueNote(reasons) }
        if reasons.isEmpty { return "the Mac this build was deployed to was removed" }
        if reasons.values.joined().allSatisfy({ $0 == .busy || $0 == .paused }) { return nil }
        return queueNote(reasons)
    }

    /// `"<machine>: <reason>, <reason>; <machine>: <reason>"`, machines sorted by name.
    public static func queueNote(_ reasons: [String: [Ineligibility]]) -> String {
        guard !reasons.isEmpty else { return "no machines registered" }
        return reasons.sorted { $0.key < $1.key }
            .map { "\($0.key): \($0.value.map(\.description).joined(separator: ", "))" }
            .joined(separator: "; ")
    }

    /// Why each machine (in the given order) cannot take the job; empty when it can. The machines are judged together,
    /// because which Xcode a job gets depends on all of them:
    ///
    /// 1. While a usable machine has an Xcode matching the request, only such machines take the job.
    /// 2. Otherwise, while a usable machine is making a VM image that matches, or installing or preparing such an Xcode,
    ///    the job waits for that.
    /// 3. Otherwise the job gets the nearest newer version a usable machine has (`XcodeVersion.pick`): an update
    ///    replaced the one the workflow names, and waiting for it would never end.
    ///
    /// Usable: the machine could take the job now or once its running work ends. One that is offline, paused, out of
    /// disk with nothing running or without the tools does not make others wait for its Xcode, but one silent only for
    /// a moment (`recentlySeen`) does, so a restart does not build a release with another Xcode.
    static func ineligibility(of job: QueuedJob, on machines: [MachineSnapshot], minFreeDiskGB: Double) -> [[Ineligibility]] {
        let usable = machines.filter { isUsable($0, for: job, minFreeDiskGB: minFreeDiskGB) }
        let offers = usable.compactMap { XcodeVersion.pick($0.xcodeVersions, requested: job.xcode) }
        let matches = { XcodeVersion.matches(requested: job.xcode, installed: $0) }
        let accepted: (String) -> Bool
        if offers.contains(where: matches) || usable.contains(where: { $0.isGetting(matches) }) {
            accepted = matches
        } else if let nearest = XcodeVersion.pick(offers, requested: job.xcode) {
            accepted = { matches($0) || !XcodeVersion.isOlder(nearest, than: $0) }
        } else {
            // None is usable: each says what keeps it, by what it would build with itself.
            accepted = { _ in true }
        }
        return machines.map { ineligibility(of: job, on: $0, minFreeDiskGB: minFreeDiskGB, acceptingXcode: accepted) }
    }

    private static func isUsable(_ machine: MachineSnapshot, for job: QueuedJob, minFreeDiskGB: Double) -> Bool {
        guard machine.isOnline || machine.recentlySeen else { return false }
        var machine = machine
        machine.isOnline = true
        return ineligibility(of: job, on: machine, minFreeDiskGB: minFreeDiskGB, acceptingXcode: { _ in true }).allSatisfy {
            switch $0 {
            case .busy, .preparingVMImage, .xcodeMissing, .noVMImage, .vmImageFailed: true
            case .xcodeNotReady(_, let problem, let exports): !exports || problem.passes
            case .lowDisk: machine.runningJobs > 0
            default: false
            }
        }
    }

    /// The one-machine case of the above.
    static func ineligibility(of job: QueuedJob, on machine: MachineSnapshot, minFreeDiskGB: Double) -> [Ineligibility] {
        ineligibility(of: job, on: [machine], minFreeDiskGB: minFreeDiskGB)[0]
    }

    /// Empty when the machine can take the job with an Xcode `accepted` allows. An offline machine reports only that,
    /// since its data is stale.
    private static func ineligibility(
        of job: QueuedJob, on machine: MachineSnapshot, minFreeDiskGB: Double, acceptingXcode accepted: (String) -> Bool
    ) -> [Ineligibility] {
        if let pinned = job.pinnedMachineID, pinned != machine.id { return [.notPinned] }
        guard machine.isOnline else { return [.offline] }
        // An outdated worker could not even read the assignment; its other data says nothing about this job.
        guard job.requiredCapabilities.isSubset(of: machine.capabilities) else { return [.workerOutdated] }
        var reasons: [Ineligibility] = []
        // First, so a queue note reads "mini: builds paused, Xcode 27.2 not installed".
        if machine.paused { reasons.append(.paused) }
        // A VM machine with no ready slot says why, not that it is busy.
        if let problem = machine.vmNotReady { reasons.append(.vmNotReady(problem)) }
        else if machine.freeSlots <= 0 { reasons.append(machine.slotTakenByImageBuild ?? .busy) }
        let xcode = XcodeVersion.pick(machine.xcodeVersions, requested: job.xcode).flatMap { accepted($0) ? $0 : nil }
        if xcode == nil {
            let missing = machine.missingXcode(job.xcode)
            if !reasons.contains(missing) { reasons.append(missing) }
        }
        if job.exportsArchive, let xcode, let problem = machine.exportProblem(xcode) { reasons.append(problem) }
        let minimum = machine.minimumFreeGB(server: minFreeDiskGB)
        if machine.freeDiskGB < minimum {
            reasons.append(.lowDisk(freeGB: machine.freeDiskGB, minimumGB: minimum))
        }
        // In a VM, the job installs its own tools, as on Xcode Cloud.
        if !machine.vm { reasons += job.tools.filter { !machine.tools.contains($0) }.map(Ineligibility.toolMissing) }
        // A VM machine always can: its host keychain signs nothing, and the server's identity is checked below.
        if job.signsOnHost, !machine.canSign { reasons.append(.cannotSign) }
        if job.needsXcodeAccount, machine.vm { reasons.append(.needsTeamKey) }
        // A VM signs with the server's identity (or its worker's own); a host with its own keychain, as before.
        if machine.vm, !machine.vmOwnIdentity, let problem = job.signingProblem { reasons.append(.noSigningIdentity(problem)) }
        // Host and VM Macs alike: the export runs on the Mac itself, and signs with its certificate or the server's.
        if let problem = job.developerIDProblem, !machine.hasDeveloperID(teamID: job.teamID) {
            reasons.append(.noDeveloperID(problem))
        }
        if let platform = job.simulatorPlatform,
            !(xcode.flatMap { machine.simulatorRuntimesByXcode?[$0] } ?? machine.simulatorRuntimes)
                .contains(where: { $0.hasPrefix(platform.ciName + " ") })
        {
            reasons.append(.simulatorMissing(platform.ciName))
        }
        return reasons
    }

    /// Lower is better; the name breaks ties so plans are deterministic.
    private static func rank(_ machine: MachineSnapshot) -> (Int, Int, Double, Int, String) {
        (machine.runningJobs == 0 ? 0 : 1, -machine.performanceCores, -machine.freeDiskGB,
         machine.onACPower ? 0 : 1, machine.name)
    }
}
