import Foundation
import HangarCore
import Logging
import Synchronization

/// Whether this Mac's Xcodes can build and export right now. After an update a new Xcode may still be copied, need its
/// first launch, or its license accepted, and `xcodebuild` then fails every job. The worker runs the first launch
/// itself, without sudo; the license needs an administrator, and Hangar never accepts it on its own.
///
/// An Xcode found ready stays so until its bundle changes (`XcodeFingerprint`). One that is not is asked again at every
/// report, so the owner's command counts within half a minute.
public final class XcodeReadiness: Sendable {
    /// `xcodebuild` answers these in a fraction of a second. One that does not hangs in Gatekeeper's question.
    static let checkLimit: Duration = .seconds(20)
    static let firstLaunchLimit: Duration = .seconds(30 * 60)
    /// Unchanged for this long before its first launch: an Xcode being copied is left alone.
    static let stableFor: TimeInterval = 120
    static let incompleteFor: TimeInterval = 3600
    /// Every try of an Xcode that hangs may put another question on the owner's screen.
    static let hungRetry: TimeInterval = 600

    private struct Entry {
        var fingerprint: XcodeFingerprint?
        var since: Date
        var checkedAt: Date?
        var problem: XcodeProblem?
        var launching = false
        var launched = false
    }

    private let runner: any ProcessRunner
    private let clock: any Clock<Duration>
    private let now: @Sendable () -> Date
    /// False only looks (`hangar-worker doctor`).
    private let runsFirstLaunch: Bool
    private let entries = Mutex<[String: Entry]>([:])
    private let logger = Logger(label: "app.hangar.worker.xcode")

    public init(
        runner: any ProcessRunner, clock: any Clock<Duration> = ContinuousClock(), now: @escaping @Sendable () -> Date = Date.init,
        runsFirstLaunch: Bool = true
    ) {
        self.runner = runner
        self.clock = clock
        self.now = now
        self.runsFirstLaunch = runsFirstLaunch
    }

    /// `xcodes`, each with what keeps it from being used.
    public func checked(_ xcodes: [InstalledXcode]) async -> [InstalledXcode] {
        await withTaskGroup(of: (Int, XcodeProblem?).self) { group in
            for (index, xcode) in xcodes.enumerated() { group.addTask { (index, await self.problem(with: xcode)) } }
            var checked = xcodes
            for await (index, problem) in group { checked[index].problem = problem }
            return checked
        }
    }

    /// Nil when `xcode` can be used now.
    public func problem(with xcode: InstalledXcode) async -> XcodeProblem? {
        let fingerprint = XcodeFingerprint(path: xcode.path)
        let date = now()
        let entry = entries.withLock { entries -> Entry in
            if let known = entries[xcode.path], known.fingerprint == fingerprint { return known }
            // An incomplete bundle changes all the time: it counts from when it was first seen so.
            let incomplete = entries[xcode.path].flatMap { $0.fingerprint?.isComplete == true ? nil : $0.since }
            let fresh = Entry(fingerprint: fingerprint, since: fingerprint?.isComplete == true ? date : incomplete ?? date)
            entries[xcode.path] = fresh
            return fresh
        }
        guard let fingerprint, fingerprint.isComplete else {
            return date.timeIntervalSince(entry.since) < Self.incompleteFor
                ? XcodeProblem(state: XcodeProblem.installing, detail: "is still being installed")
                : XcodeProblem(state: XcodeProblem.broken, detail: "is not completely installed: install it again")
        }
        if entry.launching { return Self.preparing }
        if entry.checkedAt != nil, entry.problem == nil { return nil }
        if let checkedAt = entry.checkedAt, entry.problem?.state == XcodeProblem.unknown,
            date.timeIntervalSince(checkedAt) < Self.hungRetry
        {
            return entry.problem
        }
        let problem = await check(xcode, entry: entry, now: date)
        entries.withLock { entries in
            // Replaced meanwhile: the next look starts afresh.
            guard entries[xcode.path]?.fingerprint == fingerprint else { return }
            entries[xcode.path]?.checkedAt = date
            entries[xcode.path]?.problem = problem
        }
        return problem
    }

    private static let preparing = XcodeProblem(state: XcodeProblem.preparing, detail: "is being prepared by the worker (its first launch)")

    private func check(_ xcode: InstalledXcode, entry: Entry, now: Date) async -> XcodeProblem? {
        let tool = GuestSSH.quote(xcode.path + "/Contents/Developer/usr/bin/xcodebuild")
        switch await run(xcode, ["-license", "check"]) {
        case nil:
            return XcodeProblem(
                state: XcodeProblem.unknown, detail: "does not start: macOS probably asks on that Mac whether to open it. Open Xcode there once",
                command: "open \(GuestSSH.quote(xcode.path))")
        case let outcome? where outcome.exitCode != 0:
            // 69 (EX_UNAVAILABLE): "User has NOT agreed to license".
            guard outcome.exitCode == 69 || outcome.output.localizedCaseInsensitiveContains("license") else {
                let detail = outcome.output.split(separator: "\n").last.map(String.init) ?? "xcodebuild exited with \(outcome.exitCode)"
                return XcodeProblem(state: XcodeProblem.broken, detail: "does not run: \(detail)")
            }
            return XcodeProblem(
                state: XcodeProblem.license, detail: "needs its license accepted by an administrator", command: "sudo \(tool) -license accept")
        default: break
        }
        if let outcome = await run(xcode, ["-checkFirstLaunchStatus"]), outcome.exitCode == 0 { return nil }
        if !runsFirstLaunch || entry.launched {
            return XcodeProblem(
                state: XcodeProblem.firstLaunch, detail: "needs its first launch run by an administrator", command: "sudo \(tool) -runFirstLaunch")
        }
        if now.timeIntervalSince(entry.since) >= Self.stableFor { startFirstLaunch(xcode) }
        return Self.preparing
    }

    /// Off the report, which must not wait for it.
    private func startFirstLaunch(_ xcode: InstalledXcode) {
        let started = entries.withLock { entries -> Bool in
            guard let entry = entries[xcode.path], !entry.launching, !entry.launched else { return false }
            entries[xcode.path]?.launching = true
            return true
        }
        guard started else { return }
        logger.notice("Xcode \(xcode.version) (\(xcode.build)) needs its first launch: running it")
        Task {
            let outcome = await run(xcode, ["-runFirstLaunch"], limit: Self.firstLaunchLimit)
            let result = outcome.map { "exited with \($0.exitCode): \($0.output.split(separator: "\n").suffix(3).joined(separator: " | "))" }
            logger.notice("Xcode \(xcode.version)'s first launch \(result ?? "did not finish")")
            entries.withLock { entries in
                entries[xcode.path]?.launching = false
                entries[xcode.path]?.launched = true
            }
        }
    }

    /// Nil when it did not answer within `limit`.
    private func run(_ xcode: InstalledXcode, _ arguments: [String], limit: Duration = checkLimit) async -> ProcessOutcome? {
        var environment = CIEnvironment.identityEnvironment(from: ProcessInfo.processInfo.environment)
        environment["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        let command = ProcessCommand(
            executable: xcode.path + "/Contents/Developer/usr/bin/xcodebuild", arguments: arguments, environment: environment)
        do {
            return try await runner.run(command, limit: limit, clock: clock)
        } catch {
            return ProcessOutcome(exitCode: -1, output: "\(error)")
        }
    }
}
