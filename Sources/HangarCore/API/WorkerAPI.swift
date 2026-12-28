import Foundation

public struct JobAssignment: Codable, Equatable, Sendable {
    public var job: Job
    public var app: App
    public var workflow: Workflow
    /// The workflow's key in `.hangar.yml` (`CI_WORKFLOW`).
    public var workflowName: String
    public var buildNumber: Int
    public var commit: String
    public var ref: String
    public var environment: [EnvEntry]
    /// The server's Apple Development identity: only in the assignment of an archive on a VM machine, whose guest
    /// installs it in a keychain made for the job. Host workers never get it.
    public var signingIdentity: JobSigningIdentity?
    /// The server's App Store Connect key, for the worker's own `xcodebuild` and App Store Connect calls: a host Mac's
    /// archive, test, export and upload, or a VM Mac's host-side export and upload. Never in `environment`, and a VM
    /// host never passes it to its guest.
    public var appStoreConnectKey: AppStoreConnectKey?
    /// The Xcode the workflow asks for, when no Mac has it and `workflow.xcode` names the newer one this Mac builds
    /// with instead (`XcodeVersion.pick`): a worker from before the rule then builds too. Nil when it has it.
    public var requestedXcode: String?

    public init(
        job: Job, app: App, workflow: Workflow, workflowName: String, buildNumber: Int, commit: String, ref: String,
        environment: [EnvEntry], signingIdentity: JobSigningIdentity? = nil, appStoreConnectKey: AppStoreConnectKey? = nil,
        requestedXcode: String? = nil
    ) {
        self.requestedXcode = requestedXcode
        self.signingIdentity = signingIdentity
        self.appStoreConnectKey = appStoreConnectKey
        self.job = job
        self.app = app
        self.workflow = workflow
        self.workflowName = workflowName
        self.buildNumber = buildNumber
        self.commit = commit
        self.ref = ref
        self.environment = environment
    }
}

public struct HeartbeatRequest: Codable, Equatable, Sendable {
    public var report: MachineReport

    public init(report: MachineReport) { self.report = report }
}

/// The server has a different `hangar-worker` than the one that just heartbeated. `sha256` is the binary
/// `GET /install/hangar-worker` serves. Absent when the worker did not report its own hash, or the two match.
public struct WorkerUpdate: Codable, Equatable, Sendable {
    public var sha256: String

    public init(sha256: String) { self.sha256 = sha256 }
}

public struct HeartbeatResponse: Codable, Equatable, Sendable {
    public var cancelJobIDs: [UUID]
    public var workerUpdate: WorkerUpdate?
    /// The Xcode versions queued and running jobs ask for, on any machine: a VM worker keeps every image one of them
    /// picks. Nil from an older server, and then the worker removes no image.
    public var xcodesNeeded: [String]?
    /// The owner asked to import an identity from this Mac's keychain (Settings › Signing): export it and send it to
    /// `POST keychain-exports/{id}`. Nil when nothing is asked, and from an older server.
    public var keychainExport: KeychainExportRequest?
    /// Builds are paused on this Mac: a VM worker then starts no image build either. Nil from an older server.
    public var paused: Bool?

    public init(
        cancelJobIDs: [UUID] = [], workerUpdate: WorkerUpdate? = nil, xcodesNeeded: [String]? = nil,
        keychainExport: KeychainExportRequest? = nil, paused: Bool? = nil
    ) {
        self.paused = paused
        self.keychainExport = keychainExport
        self.cancelJobIDs = cancelJobIDs
        self.workerUpdate = workerUpdate
        self.xcodesNeeded = xcodesNeeded
    }
}

public struct StepUpdate: Codable, Equatable, Sendable {
    public var name: String
    public var status: StepStatus
    public var at: Date
    /// Replaces the step's detail when set; see `StepRecord.detail`.
    public var detail: String?
    /// Replaces the step's stages when set.
    public var stages: [StepStage]?

    public init(name: String, status: StepStatus, at: Date, detail: String? = nil, stages: [StepStage]? = nil) {
        self.name = name
        self.status = status
        self.at = at
        self.detail = detail
        self.stages = stages
    }
}

public struct LogEntry: Codable, Equatable, Sendable {
    public var t: Date
    public var step: String
    public var line: String

    public init(t: Date, step: String, line: String) {
        self.t = t
        self.step = step
        self.line = line
    }
}

public struct LogBatch: Codable, Equatable, Sendable {
    public var entries: [LogEntry]

    public init(entries: [LogEntry]) { self.entries = entries }
}

public struct JobResult: Codable, Equatable, Sendable {
    public var status: JobStatus
    public var failureReason: String?
    public var outputs: [String: String]

    public init(status: JobStatus, failureReason: String? = nil, outputs: [String: String] = [:]) {
        self.status = status
        self.failureReason = failureReason
        self.outputs = outputs
    }
}

/// An export the owner asked of this Mac's worker: the identity by its certificate's SHA-1.
public struct KeychainExportRequest: Codable, Equatable, Sendable {
    public var id: UUID
    public var sha1: String

    public init(id: UUID, sha1: String) {
        self.id = id
        self.sha1 = sha1
    }
}

/// `POST /worker/keychain-exports/{id}`: the exported identity under a one-time password, or why there is none.
public struct KeychainExportUpload: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public var p12: Data?
    public var password: String?
    /// Why the export failed (the prompt was denied, the identity is gone), for the owner.
    public var error: String?

    public init(p12: Data, password: String) {
        self.p12 = p12
        self.password = password
    }

    public init(error: String) { self.error = error }

    public var description: String { error.map { "<export failed: \($0)>" } ?? "<identity>" }
    public var debugDescription: String { description }
}
