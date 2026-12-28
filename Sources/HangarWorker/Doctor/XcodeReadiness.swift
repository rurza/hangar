import Foundation
import HangarCore
import Logging
import Synchronization

/// What is known about this Mac's own Xcodes. After an update a new Xcode may still be copied, need its first launch,
/// or its license accepted. The worker runs the first launch itself, without sudo; the license needs root, so it is
/// accepted by the helper the owner installed for that (`XcodeLicenseHelper`), or else by an administrator.
///
/// Looking must never stop builds: `xcodebuild` is asked in the background, one question at a time, and whoever wants
/// to know gets what is known at once. A question without an answer means nothing is known, which keeps nobody from
/// building. Only a license `xcodebuild` itself says is not accepted does, and only while that is fresh.
///
/// An Xcode found ready stays so until its bundle changes (`XcodeFingerprint`). Any other is asked again at every
/// report, so the owner's command counts within a minute.
///
/// A first launch starts only while no job runs and builds are not paused, one at a time, and is tried again like a
/// failed VM image. On a Mac that is never idle, the first try gets its turn once it waited for `reserveAfter`: the worker
/// then takes no new job until the running ones have ended. Jobs that need the Xcode wait for a first launch that
/// runs, but no longer than `holdLimit`.
public final class XcodeReadiness: Sendable {
    /// `xcodebuild` answers in a fraction of a second, but may take far longer the first time after an update.
    static let checkLimit: Duration = .seconds(180)
    static let firstLaunchLimit: Duration = .seconds(30 * 60)
    /// Unchanged for this long before its first launch: an Xcode being copied is left alone.
    static let stableFor: TimeInterval = 120
    static let incompleteFor: TimeInterval = 3600
    /// Every question to an Xcode that does not answer may put another one of macOS's on the owner's screen.
    static let unansweredRetry: TimeInterval = 600
    /// A license not accepted when last asked, longer ago than this, is not known to be missing.
    static let licenseFreshFor: TimeInterval = 600
    static let holdLimit: TimeInterval = 600
    /// The license helper looks at least every three minutes; a license still missing after this is not coming from it.
    static let acceptLimit: TimeInterval = 300
    static let retryAfter: [TimeInterval] = [300, 900, 2700, 7200]
    static let reserveAfter: TimeInterval = 1800

    private enum Finding: Equatable {
        case ready, licenseMissing, needsFirstLaunch
        case unknown(String)
    }

    private struct Entry {
        var fingerprint: XcodeFingerprint?
        var since: Date
        var checkedAt: Date?
        var finding: Finding?
        /// Since when its license is known not to be accepted.
        var unlicensedSince: Date?
        /// Since when it is known to need its first launch.
        var neededSince: Date?
        var launches = 0
        var nextLaunchAt: Date?
    }

    private struct Launch {
        var xcode: InstalledXcode
        var fingerprint: XcodeFingerprint
        var startedAt: Date
    }

    private struct State {
        var entries: [String: Entry] = [:]
        var looking: Task<Void, Never>?
        var launch: Launch?
        var launchTask: Task<Void, Never>?
        /// What the server last said; nil until it answered.
        var paused: Bool?
        /// The worker replaces itself or stops: no first launch starts.
        var closed = false
    }

    private let runner: any ProcessRunner
    private let clock: any Clock<Duration>
    private let now: @Sendable () -> Date
    private let licenseHelper: @Sendable () -> XcodeLicenseHelper.State
    private let state = Mutex(State())
    private let logger = Logger(label: "app.hangar.worker.xcode")

    public init(
        runner: any ProcessRunner, clock: any Clock<Duration> = ContinuousClock(), now: @escaping @Sendable () -> Date = Date.init,
        licenseHelper: @escaping @Sendable () -> XcodeLicenseHelper.State = { .missing }
    ) {
        self.licenseHelper = licenseHelper
        self.runner = runner
        self.clock = clock
        self.now = now
    }

    // MARK: What others ask

    /// `xcodes`, each with what is known to be wrong with it now. Has `xcodebuild` asked again in the background where
    /// that is due; the next report knows the answer. Never starts a first launch.
    public func checked(_ xcodes: [InstalledXcode]) -> [InstalledXcode] {
        let seen = xcodes.map { xcode in
            var xcode = xcode
            let fingerprint = XcodeFingerprint(path: xcode.path)
            xcode.problem = state.withLock { state in
                observe(xcode, fingerprint, in: &state)
                return problem(with: xcode, fingerprint, in: state, forNewJobs: true)
            }
            return xcode
        }
        look(at: xcodes)
        return seen
    }

    /// What is known to be wrong with `xcode` now, or nil, for a job that runs already.
    public func problem(with xcode: InstalledXcode) -> XcodeProblem? {
        let fingerprint = XcodeFingerprint(path: xcode.path)
        return state.withLock { problem(with: xcode, fingerprint, in: $0, forNewJobs: false) }
    }

    /// The questions and the first launch under way have ended.
    public func settle() async {
        while let task = state.withLock({ $0.launchTask ?? $0.looking }) { await task.value }
    }

    // MARK: The worker's loop

    /// A heartbeat was answered. No first launch before one: until then the worker does not know whether it is paused.
    func heard(paused: Bool) { state.withLock { $0.paused = paused } }

    /// A first launch runs, which a restart of the worker would cut off. One that does not even end when it is stopped
    /// does not count for ever.
    var isBusy: Bool { state.withLock { launchRuns($0) } }

    private func launchRuns(_ state: State) -> Bool {
        state.launch.map { now().timeIntervalSince($0.startedAt) < Double(Self.firstLaunchLimit.components.seconds) + 60 } ?? false
    }

    /// The worker takes no new job until the running ones have ended: a first launch has waited long enough.
    public var isReserving: Bool { state.withLock { reserving($0) != nil } }

    /// Keeps a first launch from starting while the worker replaces itself; false while one runs.
    func beginUpdate() -> Bool {
        state.withLock { state in
            guard !launchRuns(state) else { return false }
            state.closed = true
            return true
        }
    }

    func endUpdate() { state.withLock { $0.closed = false } }

    /// The worker stops: ends what runs.
    func stop() {
        let tasks = state.withLock { state in
            state.closed = true
            return [state.looking, state.launchTask]
        }
        for task in tasks { task?.cancel() }
    }

    /// Runs the first launch that is due, if any. Called only while no job runs.
    func runDueFirstLaunch() {
        state.withLock { state in
            guard state.launch == nil, !state.closed, state.paused == false else { return }
            let due = state.entries.first { isDue($0.value) }
            guard let (path, entry) = due, let fingerprint = entry.fingerprint, XcodeFingerprint(path: path) == fingerprint else { return }
            let xcode = InstalledXcode(version: fingerprint.xcode.version, build: fingerprint.xcode.build, path: path)
            state.launch = Launch(xcode: xcode, fingerprint: fingerprint, startedAt: now())
            state.launchTask = Task { await self.firstLaunch(of: xcode, fingerprint) }
        }
    }

    // MARK: State

    private func observe(_ xcode: InstalledXcode, _ fingerprint: XcodeFingerprint?, in state: inout State) {
        let known = state.entries[xcode.path]
        if let known, known.fingerprint == fingerprint { return }
        // An incomplete bundle changes all the time: it counts from when it was first seen so.
        let incomplete = known.flatMap { $0.fingerprint?.isComplete == true ? nil : $0.since }
        state.entries[xcode.path] = Entry(
            fingerprint: fingerprint, since: fingerprint?.isComplete == true ? now() : incomplete ?? now())
    }

    private func isDue(_ entry: Entry) -> Bool {
        let now = now()
        return entry.finding == .needsFirstLaunch && now.timeIntervalSince(entry.since) >= Self.stableFor
            && entry.nextLaunchAt.map { $0 <= now } ?? true
    }

    /// The Xcode whose first try the running jobs have kept waiting for too long. Later tries wait for an idle moment:
    /// one that always fails must not hold up builds again and again.
    private func reserving(_ state: State) -> String? {
        guard state.launch == nil, !state.closed, state.paused == false else { return nil }
        return state.entries.first { _, entry in
            isDue(entry) && entry.launches == 0
                && entry.neededSince.map { now().timeIntervalSince($0) >= Self.reserveAfter } ?? false
        }?.key
    }

    /// `forNewJobs`: a first launch that waits for the running jobs keeps new ones away, but not those it waits for.
    private func problem(
        with xcode: InstalledXcode, _ fingerprint: XcodeFingerprint?, in state: State, forNewJobs: Bool
    ) -> XcodeProblem? {
        let now = now()
        let entry = state.entries[xcode.path].flatMap { $0.fingerprint == fingerprint ? $0 : nil }
        guard let fingerprint, fingerprint.isComplete else {
            return now.timeIntervalSince(entry?.since ?? now) < Self.incompleteFor
                ? XcodeProblem(state: XcodeProblem.installing, detail: "is still being installed")
                : XcodeProblem(state: XcodeProblem.broken, detail: "is not completely installed: install it again")
        }
        let tool = "sudo " + GuestSSH.quote(Self.tool(xcode))
        if let launch = state.launch, launch.xcode.path == xcode.path, launch.fingerprint == fingerprint {
            return now.timeIntervalSince(launch.startedAt) < Self.holdLimit
                ? XcodeProblem(state: XcodeProblem.preparing, detail: "is being prepared by the worker (its first launch)")
                : XcodeProblem(state: XcodeProblem.firstLaunch, detail: "is still in its first launch, which takes unusually long")
        }
        switch entry?.finding {
        case nil, .ready: return nil
        case .licenseMissing:
            guard let checkedAt = entry?.checkedAt, now.timeIntervalSince(checkedAt) < Self.licenseFreshFor else {
                return XcodeProblem(state: XcodeProblem.unknown, detail: "has not said lately whether its license is accepted")
            }
            let helped = licenseHelper() == .installed
            if helped, let since = entry?.unlicensedSince, now.timeIntervalSince(since) < Self.acceptLimit {
                return XcodeProblem(state: XcodeProblem.preparing, detail: "has a new license, which is being accepted by Hangar")
            }
            return XcodeProblem(
                state: XcodeProblem.license, detail: "needs its license accepted by an administrator", command: tool + " -license accept",
                lastingCommand: helped ? nil : WorkerCommandLine.current().asRoot("xcode-license", "install"))
        case .needsFirstLaunch:
            if forNewJobs, reserving(state) == xcode.path {
                return XcodeProblem(state: XcodeProblem.preparing, detail: "waits for the running builds to end, for its first launch")
            }
            return XcodeProblem(
                state: XcodeProblem.firstLaunch,
                detail: (entry?.launches ?? 0) == 0
                    ? "needs its first launch, which the worker runs once no build does"
                    : "needs its first launch, which failed and is tried again; it may take an administrator",
                command: tool + " -runFirstLaunch")
        case .unknown(let detail): return XcodeProblem(state: XcodeProblem.unknown, detail: detail)
        }
    }

    // MARK: Asking xcodebuild

    private func look(at xcodes: [InstalledXcode]) {
        state.withLock { state in
            let due = xcodes.filter { isLookDue($0, in: state) }
            guard state.looking == nil, !due.isEmpty else { return }
            state.looking = Task {
                for xcode in due where !Task.isCancelled { await self.look(at: xcode) }
                self.state.withLock { $0.looking = nil }
            }
        }
    }

    private func isLookDue(_ xcode: InstalledXcode, in state: State) -> Bool {
        guard let entry = state.entries[xcode.path], entry.fingerprint?.isComplete == true, state.launch?.xcode.path != xcode.path
        else { return false }
        switch entry.finding {
        case .ready: return false
        case .unknown: return entry.checkedAt.map { now().timeIntervalSince($0) >= Self.unansweredRetry } ?? true
        case nil, .licenseMissing, .needsFirstLaunch: return true
        }
    }

    private func look(at xcode: InstalledXcode) async {
        guard let fingerprint = XcodeFingerprint(path: xcode.path) else { return }
        let finding = await find(xcode)
        guard !Task.isCancelled else { return }
        let changed = state.withLock { state -> Bool in
            // Replaced meanwhile: the answer is about another Xcode.
            guard var entry = state.entries[xcode.path], entry.fingerprint == fingerprint else { return false }
            let changed = entry.finding != finding
            entry.checkedAt = now()
            entry.finding = finding
            entry.unlicensedSince = finding == .licenseMissing ? entry.unlicensedSince ?? now() : nil
            if finding == .needsFirstLaunch { entry.neededSince = entry.neededSince ?? now() }
            state.entries[xcode.path] = entry
            return changed
        }
        if changed { logger.info("Xcode \(xcode.version) (\(xcode.build)): \(finding)") }
    }

    private func find(_ xcode: InstalledXcode) async -> Finding {
        let limit = Self.checkLimit.components.seconds / 60
        guard let license = await run(xcode, ["-license", "check"]) else {
            return .unknown("did not answer within \(limit) minutes; if macOS asks on that Mac whether to open it, open it there once")
        }
        // "User has NOT agreed to license, returning code 69."
        if license.exitCode == 69 { return .licenseMissing }
        // -runFirstLaunch agrees to the license as well, so it comes only after one that is known to be accepted.
        guard license.exitCode == 0 else { return .unknown("could not be checked: \(Self.lastLine(license))") }
        guard let status = await run(xcode, ["-checkFirstLaunchStatus"]) else {
            return .unknown("did not say within \(limit) minutes whether it needs its first launch")
        }
        if status.exitCode == 0 { return .ready }
        return status.exitCode > 0 ? .needsFirstLaunch : .unknown("could not be checked: \(Self.lastLine(status))")
    }

    private static func lastLine(_ outcome: ProcessOutcome) -> String {
        outcome.output.split(separator: "\n").last.map(String.init) ?? "xcodebuild exited with \(outcome.exitCode)"
    }

    private func firstLaunch(of xcode: InstalledXcode, _ fingerprint: XcodeFingerprint) async {
        logger.notice("Xcode \(xcode.version) (\(xcode.build)) needs its first launch: running it")
        let outcome = await run(xcode, ["-runFirstLaunch"], limit: Self.firstLaunchLimit)
        let result = outcome.map { "exited with \($0.exitCode): \($0.output.split(separator: "\n").suffix(3).joined(separator: " | "))" }
        logger.notice("Xcode \(xcode.version)'s first launch \(result ?? "did not finish")")
        // Of an Xcode that was replaced meanwhile, it says nothing about the new one.
        state.withLock { state in
            guard var entry = state.entries[xcode.path], entry.fingerprint == fingerprint else { return }
            entry.launches += 1
            entry.nextLaunchAt = now().addingTimeInterval(Self.retryAfter[min(entry.launches, Self.retryAfter.count) - 1])
            state.entries[xcode.path] = entry
        }
        state.withLock {
            $0.launch = nil
            $0.launchTask = nil
        }
        // Whether it helped is for xcodebuild to say.
        if !Task.isCancelled { look(at: [xcode]) }
    }

    private static func tool(_ xcode: InstalledXcode) -> String { xcode.path + "/Contents/Developer/usr/bin/xcodebuild" }

    /// Nil when it did not answer within `limit`.
    private func run(_ xcode: InstalledXcode, _ arguments: [String], limit: Duration = checkLimit) async -> ProcessOutcome? {
        var environment = CIEnvironment.identityEnvironment(from: ProcessInfo.processInfo.environment)
        environment["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        let command = ProcessCommand(executable: Self.tool(xcode), arguments: arguments, environment: environment)
        do {
            return try await runner.run(command, limit: limit, clock: clock)
        } catch {
            return ProcessOutcome(exitCode: -1, output: "\(error)")
        }
    }
}
