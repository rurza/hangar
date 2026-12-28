import Foundation
import HangarCore
import Synchronization
import Testing

@testable import HangarWorker

/// What the worker finds out about a Mac's Xcodes after an update, what it does about it, and that none of it stops builds.
@Suite(.timeLimit(.minutes(1))) struct XcodeReadinessTests {
    /// One Mac's Xcode as `xcodebuild` tells it: the answers can change between looks.
    final class FakeXcode: ProcessRunner {
        struct State {
            var licensed = true
            var launched = true
            /// Whether `-runFirstLaunch` works without sudo.
            var launches = true
            /// Every question runs into its time limit.
            var hangs = false
            /// Nothing ends, not even when it is stopped.
            var stuck = false
            /// A first launch goes on until this is false.
            var launching = false
            var commands: [ProcessCommand] = []
        }

        let state = Mutex(State())
        let clock = ExpiringClock()
        let root = NSTemporaryDirectory() + "hangar-ready-" + UUID().uuidString
        let date = Mutex(Date(timeIntervalSince1970: 1_800_000_000))

        func install(_ version: String, complete: Bool = true) throws -> InstalledXcode {
            try XcodeLocatorTests.makeXcode(
                in: URL(fileURLWithPath: root), name: "Xcode.app", version: version, build: "B" + version, complete: complete)
            return InstalledXcode(version: version, build: "B" + version, path: root + "/Xcode.app")
        }

        /// Of a Mac whose server said that builds are not paused.
        func readiness(licenseHelper: XcodeLicenseHelper.State = .missing) -> XcodeReadiness {
            let readiness = XcodeReadiness(
                runner: self, clock: clock, now: { [unowned self] in date.withLock { $0 } }, licenseHelper: { licenseHelper })
            readiness.heard(paused: false)
            return readiness
        }

        func change(_ change: @Sendable (inout State) -> Void) { state.withLock { change(&$0) } }
        func pass(_ seconds: TimeInterval) { date.withLock { $0 += seconds } }
        var firstLaunches: [ProcessCommand] { state.withLock { $0.commands.filter { $0.arguments == ["-runFirstLaunch"] } } }

        func run(_ command: ProcessCommand, onLine: @escaping @Sendable (String) -> Void) async throws -> ProcessOutcome {
            let now = state.withLock { state -> State in
                state.commands.append(command)
                return state
            }
            while now.hangs {
                clock.expire()
                try await Task.sleep(for: .milliseconds(5))
            }
            while state.withLock({ $0.stuck || ($0.launching && command.arguments == ["-runFirstLaunch"]) }) {
                try? await Task.sleep(for: .milliseconds(1))
            }
            switch command.arguments {
            case ["-license", "check"]: return ProcessOutcome(exitCode: now.licensed ? 0 : 69, output: "")
            case ["-checkFirstLaunchStatus"]: return ProcessOutcome(exitCode: now.launched ? 0 : 69, output: "")
            case ["-runFirstLaunch"]:
                state.withLock { $0.launched = $0.launches }
                return ProcessOutcome(exitCode: now.launches ? 0 : 1, output: "")
            default: return ProcessOutcome(exitCode: 1, output: "unexpected")
            }
        }
    }

    /// What a later report says once `xcodebuild` has answered.
    static func look(_ readiness: XcodeReadiness, _ xcode: InstalledXcode) async -> XcodeProblem? {
        _ = readiness.checked([xcode])
        await readiness.settle()
        return readiness.problem(with: xcode)
    }

    /// The license is the owner's to accept: the worker only says so, and sees it at the next report.
    @Test func anUnacceptedLicenseBlocksWithTheCommandUntilItIsAccepted() async throws {
        let mac = FakeXcode()
        defer { try? FileManager.default.removeItem(atPath: mac.root) }
        let xcode = try mac.install("27.4")
        let readiness = mac.readiness()
        mac.change {
            $0.licensed = false
            $0.launched = false
        }
        let problem = try #require(await Self.look(readiness, xcode))
        #expect(problem.state == XcodeProblem.license && problem.blocks && !problem.passes)
        #expect(problem.command == "sudo \(xcode.path)/Contents/Developer/usr/bin/xcodebuild -license accept")
        // The first launch would accept the license on the way.
        mac.pass(121)
        _ = await Self.look(readiness, xcode)
        readiness.runDueFirstLaunch()
        await readiness.settle()
        #expect(mac.state.withLock { $0.commands.allSatisfy { ["-license", "check"] == $0.arguments && !$0.executable.contains("sudo") } })
        mac.change {
            $0.licensed = true
            $0.launched = true
        }
        #expect(await Self.look(readiness, xcode) == nil)
        // Ready is remembered until another Xcode comes, whose own license counts.
        mac.change { $0.licensed = false }
        #expect(await Self.look(readiness, xcode) == nil)
        #expect(await Self.look(readiness, try mac.install("27.5"))?.state == XcodeProblem.license)
    }

    /// The helper gets some minutes for each new Xcode; jobs wait for it, and the owner is asked only when it did not help.
    @Test func aLicenseTheHelperAcceptsIsTheOwnersOnlyAfterSomeMinutes() async throws {
        let mac = FakeXcode()
        defer { try? FileManager.default.removeItem(atPath: mac.root) }
        let xcode = try mac.install("27.4")
        let readiness = mac.readiness(licenseHelper: .installed)
        mac.change { $0.licensed = false }
        let waiting = try #require(await Self.look(readiness, xcode))
        #expect(waiting.passes && waiting.blocks && waiting.command == nil && waiting.lastingCommand == nil)
        mac.pass(299)
        #expect(await Self.look(readiness, xcode)?.passes == true)
        mac.pass(1)
        let stuck = try #require(await Self.look(readiness, xcode))
        #expect(stuck.state == XcodeProblem.license && stuck.command != nil && stuck.lastingCommand == nil)
        #expect(await Self.look(readiness, try mac.install("27.5"))?.passes == true)
        mac.change { $0.licensed = true }
        #expect(await Self.look(readiness, try mac.install("27.5")) == nil)
    }

    @Test(arguments: [XcodeLicenseHelper.State.missing, .outdated])
    func withoutACurrentHelperTheOwnerIsToldHowToInstallIt(_ helper: XcodeLicenseHelper.State) async throws {
        let mac = FakeXcode()
        defer { try? FileManager.default.removeItem(atPath: mac.root) }
        let xcode = try mac.install("27.4")
        mac.change { $0.licensed = false }
        let problem = try #require(await Self.look(mac.readiness(licenseHelper: helper), xcode))
        #expect(problem.state == XcodeProblem.license && problem.command?.hasSuffix("-license accept") == true)
        #expect(problem.lastingCommand?.hasPrefix("sudo ") == true && problem.lastingCommand?.hasSuffix(" xcode-license install") == true)
    }

    /// Neither a question that runs into its limit nor one that never ends says anything about the license.
    @Test func aLicenseNotConfirmedLatelyDoesNotBlock() async throws {
        let mac = FakeXcode()
        defer { try? FileManager.default.removeItem(atPath: mac.root) }
        let xcode = try mac.install("27.4")
        let readiness = mac.readiness()
        mac.change { $0.licensed = false }
        #expect(await Self.look(readiness, xcode)?.blocks == true)
        mac.change { $0.stuck = true }
        _ = readiness.checked([xcode])
        mac.pass(599)
        #expect(readiness.problem(with: xcode)?.blocks == true)
        mac.pass(2)
        #expect(readiness.problem(with: xcode)?.blocks == false)
        mac.change { $0.stuck = false }
        await readiness.settle()
        #expect(await Self.look(readiness, xcode)?.blocks == true)
        mac.change { $0.hangs = true }
        #expect(await Self.look(readiness, xcode)?.state == XcodeProblem.unknown)
    }

    /// The heartbeat must go out in time, whatever xcodebuild does: the server takes a report for the state of moments ago.
    @Test func aReportNeverWaitsForXcodebuild() async throws {
        let mac = FakeXcode()
        defer {
            mac.change { $0.stuck = false }
            try? FileManager.default.removeItem(atPath: mac.root)
        }
        let xcode = try mac.install("27.4")
        let readiness = mac.readiness()
        mac.change { $0.stuck = true }
        let doctor = Doctor(
            runner: DoctorTests.scriptedRunner(), locator: XcodeLocator(runner: RecordingProcessRunner(), applicationsDirectory: mac.root),
            knownTools: [], dataDirectory: NSTemporaryDirectory(), readiness: readiness)
        for _ in 0..<3 { #expect(await doctor.report(runningJobIDs: []).xcodes == [xcode]) }
        await WorkerLoopTests.eventually { mac.state.withLock { !$0.commands.isEmpty } }
        await WorkerLoopTests.settle()
        // One question at a time.
        #expect(mac.state.withLock { $0.commands.count } == 1)
    }

    /// Too slow an answer is no answer: it blocks nothing, starts nothing, and is not asked for all the time.
    @Test func anXcodeThatDoesNotAnswerIsOnlyAWarning() async throws {
        let mac = FakeXcode()
        defer { try? FileManager.default.removeItem(atPath: mac.root) }
        let xcode = try mac.install("27.4")
        let readiness = mac.readiness()
        mac.change {
            $0.hangs = true
            $0.launched = false
        }
        let problem = try #require(await Self.look(readiness, xcode))
        #expect(problem.state == XcodeProblem.unknown && !problem.blocks)
        mac.pass(500)
        _ = await Self.look(readiness, xcode)
        readiness.runDueFirstLaunch()
        await readiness.settle()
        #expect(mac.state.withLock { $0.commands.count } == 1)
        mac.change {
            $0.hangs = false
            $0.launched = true
        }
        mac.pass(101)
        #expect(await Self.look(readiness, xcode) == nil)
    }

    @Test func theWorkerRunsTheFirstLaunchItselfOnceTheBundleIsSettled() async throws {
        let mac = FakeXcode()
        defer { try? FileManager.default.removeItem(atPath: mac.root) }
        let xcode = try mac.install("27.4")
        let readiness = mac.readiness()
        mac.change {
            $0.launched = false
            $0.launching = true
        }
        // Nobody knows that builds need it, so nothing is held up for it yet.
        let needed = try #require(await Self.look(readiness, xcode))
        #expect(needed.state == XcodeProblem.firstLaunch && !needed.blocks)
        #expect(needed.command?.hasSuffix("xcodebuild -runFirstLaunch") == true)
        mac.pass(119)
        readiness.runDueFirstLaunch()
        #expect(!readiness.isBusy)
        mac.pass(2)
        readiness.heard(paused: true)
        readiness.runDueFirstLaunch()
        #expect(!readiness.isBusy)
        readiness.heard(paused: false)
        for _ in 0..<2 { readiness.runDueFirstLaunch() }
        #expect(readiness.isBusy && !readiness.beginUpdate())
        #expect(readiness.problem(with: xcode)?.state == XcodeProblem.preparing)
        // Jobs wait for it ten minutes, not longer.
        mac.pass(601)
        #expect(readiness.problem(with: xcode)?.blocks == false && readiness.isBusy)
        mac.change { $0.launching = false }
        await readiness.settle()
        #expect(readiness.problem(with: xcode) == nil)
        #expect(mac.firstLaunches.map(\.executable) == [xcode.path + "/Contents/Developer/usr/bin/xcodebuild"])
        #expect(readiness.beginUpdate())
    }

    /// A download may have failed, or it takes an administrator: the Mac works on, and the worker tries again.
    @Test func aFailedFirstLaunchIsTriedAgainLaterAndLater() async throws {
        let mac = FakeXcode()
        defer { try? FileManager.default.removeItem(atPath: mac.root) }
        let xcode = try mac.install("27.4")
        let readiness = mac.readiness()
        mac.change {
            $0.launched = false
            $0.launches = false
        }
        _ = await Self.look(readiness, xcode)
        mac.pass(121)
        for (tries, wait) in [300.0, 900, 2700, 7200, 7200].enumerated() {
            readiness.runDueFirstLaunch()
            await readiness.settle()
            #expect(mac.firstLaunches.count == tries + 1)
            let problem = await Self.look(readiness, xcode)
            #expect(problem?.state == XcodeProblem.firstLaunch && problem?.blocks == false && problem?.command != nil)
            mac.pass(wait - 1)
            readiness.runDueFirstLaunch()
            await readiness.settle()
            #expect(mac.firstLaunches.count == tries + 1)
            mac.pass(1)
        }
        mac.change { $0.launches = true }
        readiness.runDueFirstLaunch()
        await readiness.settle()
        #expect(readiness.problem(with: xcode) == nil)
    }

    /// Xcode is replaced during a first launch: its end says nothing about the new one, whose own comes after it.
    @Test func aFirstLaunchOfAReplacedXcodeDoesNotCountForTheNewOne() async throws {
        let mac = FakeXcode()
        defer { try? FileManager.default.removeItem(atPath: mac.root) }
        let readiness = mac.readiness()
        mac.change {
            $0.launched = false
            $0.launching = true
        }
        _ = await Self.look(readiness, try mac.install("27.4"))
        mac.pass(121)
        readiness.runDueFirstLaunch()
        await WorkerLoopTests.eventually { mac.firstLaunches.count == 1 }
        let new = try mac.install("27.5")
        _ = readiness.checked([new])
        #expect(readiness.problem(with: new) == nil)
        mac.pass(121)
        readiness.runDueFirstLaunch()
        await WorkerLoopTests.settle()
        #expect(mac.firstLaunches.count == 1)
        mac.change {
            $0.launches = false
            $0.launching = false
        }
        await readiness.settle()
        #expect(await Self.look(readiness, new)?.detail.contains("failed") == false)
        mac.change { $0.launches = true }
        readiness.runDueFirstLaunch()
        await readiness.settle()
        #expect(readiness.problem(with: new) == nil && mac.firstLaunches.count == 2)
    }

    /// Two slots that are never empty at once: after half an hour the running jobs are left to end, once.
    @Test func aBusyMacMakesRoomForTheFirstTryOnly() async throws {
        let mac = FakeXcode()
        defer { try? FileManager.default.removeItem(atPath: mac.root) }
        let xcode = try mac.install("27.4")
        let readiness = mac.readiness()
        mac.change {
            $0.launched = false
            $0.launches = false
        }
        _ = await Self.look(readiness, xcode)
        mac.pass(1799)
        #expect(!readiness.isReserving)
        mac.pass(1)
        #expect(readiness.isReserving && readiness.checked([xcode])[0].problem?.passes == true)
        // Not for the jobs it waits for: they would wait for each other.
        #expect(readiness.problem(with: xcode)?.blocks == false)
        readiness.heard(paused: true)
        #expect(!readiness.isReserving)
        readiness.heard(paused: false)
        readiness.runDueFirstLaunch()
        await readiness.settle()
        _ = await Self.look(readiness, xcode)
        mac.pass(86_400)
        #expect(!readiness.isReserving)
    }

    @Test func aBundleStillBeingCopiedIsNotRun() async throws {
        let mac = FakeXcode()
        defer { try? FileManager.default.removeItem(atPath: mac.root) }
        let xcode = try mac.install("27.4", complete: false)
        let readiness = mac.readiness()
        #expect(await Self.look(readiness, xcode)?.state == XcodeProblem.installing)
        mac.pass(3601)
        #expect(await Self.look(readiness, xcode)?.state == XcodeProblem.broken)
        #expect(mac.state.withLock { $0.commands.isEmpty })
    }
}
