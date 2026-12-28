import Foundation
import HangarCore
import Synchronization
import Testing

@testable import HangarWorker

/// Which of a Mac's Xcodes can be used after an update, and what the worker does about one that cannot.
@Suite(.timeLimit(.minutes(1))) struct XcodeReadinessTests {
    /// One Mac's Xcode as `xcodebuild` tells it: the answers can change between looks.
    private final class FakeXcode: ProcessRunner {
        struct State {
            var licensed = true
            var launched = true
            /// Whether `-runFirstLaunch` works without sudo.
            var launches = true
            var hangs = false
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

        func readiness(runsFirstLaunch: Bool = true) -> XcodeReadiness {
            XcodeReadiness(
                runner: self, clock: clock, now: { [unowned self] in date.withLock { $0 } },
                runsFirstLaunch: runsFirstLaunch)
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

    /// The license is the owner's to accept: the worker only says so, and sees it at the next report.
    @Test func anUnacceptedLicenseNamesTheCommandUntilItIsAccepted() async throws {
        let mac = FakeXcode()
        defer { try? FileManager.default.removeItem(atPath: mac.root) }
        let xcode = try mac.install("27.4")
        let readiness = mac.readiness()
        mac.change { $0.licensed = false }
        let problem = try #require(await readiness.problem(with: xcode))
        #expect(problem.state == XcodeProblem.license && !problem.passes)
        #expect(problem.command == "sudo \(xcode.path)/Contents/Developer/usr/bin/xcodebuild -license accept")
        #expect(mac.state.withLock { $0.commands.allSatisfy { !$0.arguments.contains("accept") && !$0.executable.contains("sudo") } })
        mac.change { $0.licensed = true }
        #expect(await readiness.problem(with: xcode) == nil)
        // Ready is remembered until another Xcode comes, whose own license counts.
        mac.change { $0.licensed = false }
        #expect(await readiness.problem(with: xcode) == nil)
        #expect(await readiness.problem(with: try mac.install("27.5"))?.state == XcodeProblem.license)
    }

    @Test func theWorkerRunsTheFirstLaunchItselfOnceTheBundleIsSettled() async throws {
        let mac = FakeXcode()
        defer { try? FileManager.default.removeItem(atPath: mac.root) }
        let xcode = try mac.install("27.4")
        let readiness = mac.readiness()
        mac.change { $0.launched = false }
        #expect(await readiness.problem(with: xcode)?.state == XcodeProblem.preparing)
        mac.pass(60)
        #expect(await readiness.problem(with: xcode)?.passes == true)
        await WorkerLoopTests.settle()
        #expect(mac.firstLaunches.isEmpty)
        mac.pass(61)
        #expect(await readiness.problem(with: xcode)?.state == XcodeProblem.preparing)
        await Self.untilReady(readiness, xcode)
        #expect(await readiness.problem(with: xcode) == nil)
        #expect(mac.firstLaunches.map(\.executable) == [xcode.path + "/Contents/Developer/usr/bin/xcodebuild"])
    }

    /// It needs an administrator after all: one try, then the command for the owner.
    @Test func aFirstLaunchThatNeedsAnAdministratorIsTriedOnce() async throws {
        let mac = FakeXcode()
        defer { try? FileManager.default.removeItem(atPath: mac.root) }
        let xcode = try mac.install("27.4")
        let readiness = mac.readiness()
        mac.change {
            $0.launched = false
            $0.launches = false
        }
        _ = await readiness.problem(with: xcode)
        mac.pass(121)
        _ = await readiness.problem(with: xcode)
        await Self.untilReady(readiness, xcode)
        for _ in 0..<3 { #expect(await readiness.problem(with: xcode)?.state == XcodeProblem.firstLaunch) }
        #expect(mac.firstLaunches.count == 1)
    }

    /// Gatekeeper asks on the Mac's screen, as it did in the VM: the report still goes out, and does not ask every time.
    @Test func anXcodeThatDoesNotAnswerIsReportedNotWaitedFor() async throws {
        let mac = FakeXcode()
        defer { try? FileManager.default.removeItem(atPath: mac.root) }
        let xcode = try mac.install("27.4")
        let readiness = mac.readiness()
        mac.change { $0.hangs = true }
        #expect(await readiness.problem(with: xcode)?.state == XcodeProblem.unknown)
        mac.change { $0.hangs = false }
        #expect(await readiness.problem(with: xcode)?.state == XcodeProblem.unknown)
        mac.pass(601)
        #expect(await readiness.checked([xcode]) == [xcode])
    }

    @Test func aBundleStillBeingCopiedIsNotRun() async throws {
        let mac = FakeXcode()
        defer { try? FileManager.default.removeItem(atPath: mac.root) }
        let xcode = try mac.install("27.4", complete: false)
        let readiness = mac.readiness()
        #expect(await readiness.problem(with: xcode)?.state == XcodeProblem.installing)
        mac.pass(3601)
        #expect(await readiness.problem(with: xcode)?.state == XcodeProblem.broken)
        #expect(mac.state.withLock { $0.commands.isEmpty })
    }

    private static func untilReady(_ readiness: XcodeReadiness, _ xcode: InstalledXcode) async {
        while await readiness.problem(with: xcode)?.state == XcodeProblem.preparing { await Task.yield() }
    }
}
