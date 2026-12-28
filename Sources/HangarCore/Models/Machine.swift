import Foundation

public struct InstalledXcode: Codable, Equatable, Sendable {
    public var version: String
    public var build: String
    public var path: String
    /// What is wrong with it on this Mac; nil when nothing is known to be, and from an older worker.
    public var problem: XcodeProblem?

    public init(version: String, build: String, path: String, problem: XcodeProblem? = nil) {
        self.problem = problem
        self.version = version
        self.build = build
        self.path = path
    }

    /// `problem` keeps jobs from using it (`XcodeProblem.blocks`).
    public var isBlocked: Bool { problem?.blocks ?? false }
}

/// What is wrong with an Xcode on a Mac (`InstalledXcode.problem`). Most of it is only a warning: jobs use the Xcode all
/// the same unless it `blocks`. `state` is open, so an older server passes a newer worker's through, as a warning.
public struct XcodeProblem: Codable, Equatable, Sendable, CustomStringConvertible {
    /// Its bundle is incomplete: it is being copied.
    public static let installing = "installing"
    /// The worker runs its first launch, or is about to and lets the running jobs end first; or its new license is being
    /// accepted on that Mac.
    public static let preparing = "preparing"
    /// Its license is not accepted, and an administrator has to.
    public static let license = "license"
    /// Its first launch has not run: the worker does it later, or could not. A warning: builds may well work without.
    public static let firstLaunch = "firstLaunch"
    /// `xcodebuild` gave no answer that says whether it can be used. A warning.
    public static let unknown = "unknown"
    /// Its bundle has been incomplete for so long that nobody is copying it any more.
    public static let broken = "broken"

    public var state: String
    /// Follows "Xcode 27.4 ": "needs its license accepted by an administrator".
    public var detail: String
    /// The command that fixes it, for Terminal on that Mac.
    public var command: String?
    /// The command after which the worker's Mac fixes it by itself, now and next time; nil when there is none, when it
    /// has been run, and from an older worker.
    public var lastingCommand: String?

    public init(state: String, detail: String, command: String? = nil, lastingCommand: String? = nil) {
        self.lastingCommand = lastingCommand
        self.state = state
        self.detail = detail
        self.command = command
    }

    /// Goes away by itself: jobs wait for it.
    public var passes: Bool { state == Self.installing || state == Self.preparing }

    /// No job may use the Xcode now: it is not all there, its license is known not to be accepted, or its first launch
    /// is running. Whatever is only suspected keeps nobody from building.
    public var blocks: Bool { passes || state == Self.license || state == Self.broken }

    /// `detail` with the command.
    public var description: String { detail + (command.map { ": run `\($0)` there" } ?? "") }
}

/// What a worker build can do beyond the original protocol; the scheduler gives a job only to workers that have every
/// capability it needs.
public enum WorkerCapability {
    /// Runs test actions and decodes assignments that contain them.
    public static let testActions = "test-actions"
    /// Everything this build of the worker can do.
    public static let all = [testActions]
}

public struct MachineReport: Codable, Equatable, Sendable {
    public var macOSVersion: String
    public var xcodes: [InstalledXcode]
    public var chip: String
    public var performanceCores: Int
    public var memoryGB: Int
    public var freeDiskGB: Double
    public var onACPower: Bool
    public var tools: [String: String]
    public var canSignWithoutPrompt: Bool
    public var runningJobIDs: [UUID]
    /// The names of the valid code signing identities in the worker user's keychain (`security find-identity -v
    /// -p codesigning`), e.g. "Apple Distribution: Acme (TEAM123456)"; no hashes. Empty from an older worker.
    public var signingIdentities: [String]
    /// Whether Xcode on the worker has an Apple account signed in (Xcode › Settings › Accounts); nil when unknown,
    /// e.g. from an older worker.
    public var xcodeAccountSignedIn: Bool?
    /// Simulator runtimes with at least one available device, e.g. ["iOS 27.2", "visionOS 27.1"]. Empty when the
    /// worker reports none or predates the field.
    public var simulatorRuntimes: [String]
    /// `WorkerCapability` names; empty for a worker from before capabilities.
    public var capabilities: [String]
    /// SHA-256 of the running `hangar-worker`, computed when that process started. Nil from a worker that does not
    /// report it yet. The server offers a replacement when this differs from the binary it would hand out.
    public var binarySHA256: String?
    /// The macOS user the worker runs as (`NSUserName()`), the Mac's owner, e.g. "adam". Nil from a worker that does
    /// not report it. Without VM builds, a build there can read that user's files.
    public var runningUser: String?
    /// The machine's VM builds (VM builds design): present when its worker is configured for them, and then every job
    /// on it runs in a VM. Nil for a machine that builds on the host, and from an older worker.
    public var vm: VMReport?
    /// What Hangar's own files take on this Mac, clone-aware; nil until the worker's first disk sweep, and from an
    /// older worker.
    public var diskUsage: HangarDiskUsage?
    /// Whether the Mac accepts new Xcode licenses by itself (`hangar-worker xcode-license`): "installed", "outdated" or
    /// "missing". Nil from an older worker.
    public var xcodeLicenseHelper: String?
    /// The unexpired Apple Development identities in the worker user's keychain, which Settings › Signing offers to
    /// import (the certificates' public facts only, never a key). Nil from an older worker.
    public var developmentIdentities: [KeychainIdentity]?
    /// The unexpired Developer ID Application identities in the worker user's keychain: this Mac signs its Developer ID
    /// exports with them, and Settings › Signing offers to import one. Nil from an older worker: unknown, not none.
    public var developerIDIdentities: [KeychainIdentity]?

    /// The Xcodes this Mac itself may build and export with now.
    public var usableXcodeVersions: [String] { xcodes.filter { !$0.isBlocked }.map(\.version) }

    /// The identities of `kind` in the worker user's keychain; nil when its worker does not report them.
    public func identities(_ kind: SigningIdentityKind) -> [KeychainIdentity]? {
        switch kind {
        case .development: developmentIdentities
        case .developerID: developerIDIdentities
        }
    }

    public init(
        macOSVersion: String, xcodes: [InstalledXcode], chip: String, performanceCores: Int,
        memoryGB: Int, freeDiskGB: Double, onACPower: Bool, tools: [String: String],
        canSignWithoutPrompt: Bool, runningJobIDs: [UUID], signingIdentities: [String] = [],
        xcodeAccountSignedIn: Bool? = nil, simulatorRuntimes: [String] = [], capabilities: [String] = [],
        binarySHA256: String? = nil, runningUser: String? = nil, vm: VMReport? = nil, diskUsage: HangarDiskUsage? = nil,
        developmentIdentities: [KeychainIdentity]? = nil, developerIDIdentities: [KeychainIdentity]? = nil,
        xcodeLicenseHelper: String? = nil
    ) {
        self.xcodeLicenseHelper = xcodeLicenseHelper
        self.developerIDIdentities = developerIDIdentities
        self.developmentIdentities = developmentIdentities
        self.vm = vm
        self.diskUsage = diskUsage
        self.macOSVersion = macOSVersion
        self.xcodes = xcodes
        self.chip = chip
        self.performanceCores = performanceCores
        self.memoryGB = memoryGB
        self.freeDiskGB = freeDiskGB
        self.onACPower = onACPower
        self.tools = tools
        self.canSignWithoutPrompt = canSignWithoutPrompt
        self.runningJobIDs = runningJobIDs
        self.signingIdentities = signingIdentities
        self.xcodeAccountSignedIn = xcodeAccountSignedIn
        self.simulatorRuntimes = simulatorRuntimes
        self.capabilities = capabilities
        self.binarySHA256 = binarySHA256
        self.runningUser = runningUser
    }

    private enum CodingKeys: String, CodingKey {
        case macOSVersion, xcodes, chip, performanceCores, memoryGB, freeDiskGB, onACPower, tools, canSignWithoutPrompt
        case runningJobIDs, signingIdentities, xcodeAccountSignedIn, simulatorRuntimes, capabilities, binarySHA256
        case runningUser, vm, diskUsage, developmentIdentities, developerIDIdentities, xcodeLicenseHelper
    }

    /// An older worker sends none of the newer fields (`signingIdentities`, `xcodeAccountSignedIn`,
    /// `simulatorRuntimes`, `capabilities`): read as none and unknown. One from before the dedicated `hangar` user was
    /// removed may still send `headless` and `keychainProblem`; they are ignored.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        macOSVersion = try container.decode(String.self, forKey: .macOSVersion)
        xcodes = try container.decode([InstalledXcode].self, forKey: .xcodes)
        chip = try container.decode(String.self, forKey: .chip)
        performanceCores = try container.decode(Int.self, forKey: .performanceCores)
        memoryGB = try container.decode(Int.self, forKey: .memoryGB)
        freeDiskGB = try container.decode(Double.self, forKey: .freeDiskGB)
        onACPower = try container.decode(Bool.self, forKey: .onACPower)
        tools = try container.decode([String: String].self, forKey: .tools)
        canSignWithoutPrompt = try container.decode(Bool.self, forKey: .canSignWithoutPrompt)
        runningJobIDs = try container.decode([UUID].self, forKey: .runningJobIDs)
        signingIdentities = try container.decodeIfPresent([String].self, forKey: .signingIdentities) ?? []
        xcodeAccountSignedIn = try container.decodeIfPresent(Bool.self, forKey: .xcodeAccountSignedIn)
        simulatorRuntimes = try container.decodeIfPresent([String].self, forKey: .simulatorRuntimes) ?? []
        capabilities = try container.decodeIfPresent([String].self, forKey: .capabilities) ?? []
        binarySHA256 = try container.decodeIfPresent(String.self, forKey: .binarySHA256)
        runningUser = try container.decodeIfPresent(String.self, forKey: .runningUser)
        vm = try container.decodeIfPresent(VMReport.self, forKey: .vm)
        diskUsage = try container.decodeIfPresent(HangarDiskUsage.self, forKey: .diskUsage)
        xcodeLicenseHelper = try container.decodeIfPresent(String.self, forKey: .xcodeLicenseHelper)
        developmentIdentities = try container.decodeIfPresent([KeychainIdentity].self, forKey: .developmentIdentities)
        developerIDIdentities = try container.decodeIfPresent([KeychainIdentity].self, forKey: .developerIDIdentities)
    }
}

public struct Machine: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var name: String
    public var maxConcurrentJobs: Int
    public var lastSeenAt: Date?
    public var report: MachineReport?
    public var createdAt: Date
    /// Builds are turned off on this Mac: the scheduler gives it no new jobs. A job it is already running finishes,
    /// and the worker keeps reporting (and updating itself). False from an older server.
    public var paused: Bool
    /// The owner allowed VM builds on this Mac (`POST /machines/{id}/vm-builds`). Only such a machine gets VM jobs and
    /// the server's signing identity; a heartbeat that reports `vm` cannot grant it. False from an older server.
    public var vmBuilds: Bool

    public init(
        id: UUID, name: String, maxConcurrentJobs: Int = 1, lastSeenAt: Date? = nil,
        report: MachineReport? = nil, createdAt: Date, paused: Bool = false, vmBuilds: Bool = false
    ) {
        self.vmBuilds = vmBuilds
        self.id = id
        self.name = name
        self.maxConcurrentJobs = maxConcurrentJobs
        self.lastSeenAt = lastSeenAt
        self.report = report
        self.createdAt = createdAt
        self.paused = paused
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, maxConcurrentJobs, lastSeenAt, report, createdAt, paused, vmBuilds
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        maxConcurrentJobs = try container.decode(Int.self, forKey: .maxConcurrentJobs)
        lastSeenAt = try container.decodeIfPresent(Date.self, forKey: .lastSeenAt)
        report = try container.decodeIfPresent(MachineReport.self, forKey: .report)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        paused = try container.decodeIfPresent(Bool.self, forKey: .paused) ?? false
        vmBuilds = try container.decodeIfPresent(Bool.self, forKey: .vmBuilds) ?? false
    }

    public func isOnline(now: Date, timeout: TimeInterval = 90) -> Bool {
        guard let lastSeenAt else { return false }
        return now.timeIntervalSince(lastSeenAt) <= timeout
    }
}
