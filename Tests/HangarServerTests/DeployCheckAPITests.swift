import Foundation
import HangarAppStoreConnect
import HangarCore
import Hummingbird
import HummingbirdTesting
import Synchronization
import Testing

@testable import HangarServer

private let testWorkflow = """
    version: 1
    workflows:
      ci:
        project: Legilo.xcodeproj
        xcode: "27.2"
        actions:
          - test: { scheme: LegiloMobile, platform: ios }
          - { scheme: Legilo, platform: macos, export: app-store-connect }
    """

private func report(
    xcode: String = "27.2", tools: [String: String] = ["brew": "/opt/homebrew/bin/brew"], running: [UUID] = [],
    freeDisk: Double = 200, runtimes: [String] = ["iOS 27.2"], capabilities: [String] = WorkerCapability.all
) -> MachineReport {
    MachineReport(
        macOSVersion: "26.1", xcodes: [InstalledXcode(version: xcode, build: "27B48", path: "/Applications/Xcode.app")],
        chip: "M4", performanceCores: 4, memoryGB: 16, freeDiskGB: freeDisk, onACPower: true, tools: tools,
        canSignWithoutPrompt: true, runningJobIDs: running, simulatorRuntimes: runtimes, capabilities: capabilities)
}

private let clock = Date(timeIntervalSince1970: 1_800_000_000)

/// App Store Connect that only knows the app's Beta App Descriptions.
private struct DescriptionASC: AppStoreConnectClient {
    let localizations: [ASCBetaAppLocalization]
    func betaAppLocalizations(appID: String) async throws -> [ASCBetaAppLocalization] { localizations }
    func builds(appID: String, version: String?) async throws -> [ASCBuild] { [] }
    func xcodeCloudRunNumbers(appID: String) async throws -> [Int] { [] }
    func apps() async throws -> [ASCApp] { [] }
    func appIconURL(appID: String) async throws -> String? { nil }
    func betaGroups(appID: String) async throws -> [ASCBetaGroup] { [] }
    func createBetaGroup(appID: String, name: String, internal isInternal: Bool) async throws -> ASCBetaGroup {
        ASCBetaGroup(id: "x", name: name, isInternal: isInternal)
    }
    func addBuild(_ buildID: String, toBetaGroup groupID: String) async throws {}
    func setWhatToTest(buildID: String, locale: String, text: String) async throws {}
    func submitForBetaReview(buildID: String) async throws {}
}

@Suite(.timeLimit(.minutes(1))) struct DeployCheckAPITests {
    func fixture() throws -> APIFixture {
        let fixture = try APIFixture(now: { clock })
        try fixture.createApp()
        return fixture
    }

    func addMachine(_ fixture: APIFixture, _ name: String, report: MachineReport?, seen: Date = clock) throws -> Machine {
        let (machine, _) = try fixture.server.machines.create(name: name)
        if let report { try fixture.server.machines.updateReport(id: machine.id, report: report, seenAt: seen) }
        return machine
    }

    func check(_ fixture: APIFixture, _ query: String = "workflow=testflight&ref=main") async throws -> DeployCheck {
        let result = Mutex<DeployCheck?>(nil)
        try await fixture.test { client in
            try await client.execute(uri: "/api/v1/apps/legilo/deploy-check?\(query)", method: .get) { response throws in
                #expect(response.status == .ok)
                let decoded = try decode(DeployCheck.self, response)
                result.withLock { $0 = decoded }
            }
        }
        return try #require(result.withLock { $0 })
    }

    @Test func noMachinesBlocksEveryAction() async throws {
        let fixture = try fixture()
        let check = try await check(fixture)
        #expect(!check.canDeploy)
        #expect(check.blocking.map(\.action) == ["Archive – macOS · Legilo", "Archive – iOS · LegiloMobile"])
        #expect(check.machines.isEmpty)
    }

    @Test func anOfflineMachineBlocksByTheServersClock() async throws {
        let fixture = try fixture()
        _ = try addMachine(fixture, "mini", report: report(), seen: clock.addingTimeInterval(-660))
        let gone = try await check(fixture)
        #expect(!gone.canDeploy)
        #expect(gone.blocking.first?.reasons == ["mini": ["offline"]])
        #expect(gone.machines.map(\.online) == [false])

        // One that restarts comes back: the scheduler holds the job for it for ten minutes, so the deploy goes ahead.
        let restarting = try self.fixture()
        _ = try addMachine(restarting, "mini", report: report(), seen: clock.addingTimeInterval(-540))
        let check = try await check(restarting)
        #expect(check.canDeploy)
        #expect(check.warnings.first?.reasons == ["mini": ["offline"]])
    }

    @Test func aMissingXcodeBlocks() async throws {
        let fixture = try fixture()
        _ = try addMachine(fixture, "mini", report: report(xcode: "26.1"))
        let check = try await check(fixture)
        #expect(!check.canDeploy)
        #expect(check.blocking.first?.reasons["mini"] == ["Xcode 27.2 not installed"])
        #expect(check.machines.first?.problems == ["Xcode 27.2 not installed"])
    }

    /// The license waits for the owner, so the deploy sheet says it; a first launch the worker runs is only a wait.
    @Test func anXcodeThatNeedsTheOwnerBlocksAndOneBeingPreparedDoesNot() async throws {
        func check(_ problem: XcodeProblem) async throws -> DeployCheck {
            let fixture = try fixture()
            var report = report()
            report.xcodes[0].problem = problem
            _ = try addMachine(fixture, "mini", report: report)
            return try await self.check(fixture)
        }
        let license = try await check(XcodeProblem(state: XcodeProblem.license, detail: "needs its license accepted", command: "sudo x"))
        #expect(!license.canDeploy)
        #expect(license.blocking.first?.reasons == ["mini": ["Xcode 27.2 needs its license accepted: run `sudo x` there"]])
        let preparing = try await check(XcodeProblem(state: XcodeProblem.preparing, detail: "is being prepared"))
        #expect(preparing.canDeploy)
        #expect(preparing.warnings.first?.reasons == ["mini": ["Xcode 27.2 is being prepared"]])
        let failed = try await check(XcodeProblem(state: XcodeProblem.firstLaunch, detail: "needs its first launch", command: "sudo x"))
        #expect(failed.canDeploy && failed.warnings.isEmpty)
    }

    /// The deploy goes ahead, with word of the Xcode it gets.
    @Test func aReplacedXcodeIsANotice() async throws {
        let fixture = try fixture()
        _ = try addMachine(fixture, "mini", report: report(xcode: "27.3"))
        let check = try await check(fixture)
        #expect(check.canDeploy && check.warnings.isEmpty)
        #expect(check.notices.first == DeployCheckNotice(
            code: "xcode-replaced",
            message: "The workflow asks for Xcode 27.2, which no available Mac has: it will be built with Xcode 27.3. Set `xcode` in the workflow to 27.3 to silence this."))
        _ = try addMachine(fixture, "max", report: report())
        #expect(!(try await self.check(fixture)).notices.contains { $0.code == "xcode-replaced" })
    }

    @Test func aTestJobOnAnOutdatedWorkerBlocksOnlyTheTest() async throws {
        let fixture = try fixture()
        fixture.host.state.withLock { $0.files[WorkflowFile.path] = testWorkflow }
        _ = try addMachine(fixture, "mini", report: report(capabilities: []))
        let check = try await check(fixture, "workflow=ci&ref=main")
        #expect(!check.canDeploy)
        #expect(check.blocking.map(\.action) == ["Test – iOS · LegiloMobile"])
        #expect(check.blocking.first?.reasons["mini"] == ["update the worker (run the install command again)"])
    }

    /// BatFi 263: the Release workflow's test action named scheme BatFi, whose Test action is empty.
    @Test func aTestActionOnASchemeWithoutTestsBlocksTheDeploy() async throws {
        let fixture = try fixture()
        let scheme = "Legilo.xcodeproj/xcshareddata/xcschemes/LegiloMobile.xcscheme"
        fixture.host.state.withLock {
            $0.files[WorkflowFile.path] = testWorkflow
            $0.tree = RepositoryTree(paths: [scheme])
            $0.files[scheme] = #"<Scheme><TestAction shouldAutocreateTestPlan = "YES"></TestAction></Scheme>"#
        }
        _ = try addMachine(fixture, "mini", report: report())
        let check = try await check(fixture, "workflow=ci&ref=main")
        #expect(!check.canDeploy)
        #expect(check.blocking.isEmpty)
        #expect(check.workflowProblems.count == 1)
        #expect(check.workflowProblems.first?.contains("“LegiloMobile” has no tests") == true)

        try await fixture.test { client in
            let body = #"{"app": "legilo", "workflow": "ci", "ref": "main"}"#
            try await client.execute(uri: "/api/v1/builds", method: .post, headers: [.contentType: "application/json"], body: ByteBuffer(string: body)) { response in
                #expect(response.status == .unprocessableContent, "\(response.status) \(String(buffer: response.body))")
                #expect(String(buffer: response.body).contains("workflow_cannot_run"))
            }
        }
        let app = try #require(try fixture.server.apps.find(slugOrID: "legilo"))
        #expect(try fixture.server.builds.highestAssigned(appID: app.id) == nil)
    }

    @Test func aBusyMachineIsAWarningNotABlocker() async throws {
        let fixture = try fixture()
        let machine = try addMachine(fixture, "mini", report: report(freeDisk: 5))
        // Its one slot is taken by a running job.
        let other = try await fixture.server.buildService.deploy(DeployRequest(app: "legilo", workflow: "beta", ref: "main"))
        _ = try fixture.server.builds.assign(jobID: other.jobs[0].id, to: machine.id, at: clock)
        let check = try await check(fixture)
        #expect(check.canDeploy)
        #expect(check.blocking.isEmpty)
        #expect(check.warnings.first?.reasons["mini"]?.contains("busy") == true)
        #expect(check.machines.first?.problems == [])
    }

    @Test func aPausedMachineIsAWarningNotABlocker() async throws {
        let fixture = try fixture()
        let machine = try addMachine(fixture, "mini", report: report())
        _ = try fixture.server.machines.setPaused(id: machine.id, true)
        let answer = try await check(fixture)
        #expect(answer.canDeploy)
        #expect(answer.blocking.isEmpty)
        #expect(answer.warnings.map(\.action) == ["Archive – macOS · Legilo", "Archive – iOS · LegiloMobile"])
        #expect(answer.warnings.first?.reasons == ["mini": ["builds paused"]])
        let judged = try #require(answer.machines.first)
        #expect(judged.paused && judged.online)
        #expect(judged.problems.isEmpty && judged.waits == ["builds paused"])

        // Pinned to it, the build waits too.
        let pinned = try await check(fixture, "workflow=testflight&ref=main&machine=mini")
        #expect(pinned.canDeploy && pinned.blocking.isEmpty && pinned.warnings.count == 2)
    }

    @Test func aPausedMachineStillBlocksForWhatItLacks() async throws {
        let fixture = try fixture()
        let machine = try addMachine(fixture, "mini", report: report(xcode: "26.1"))
        _ = try fixture.server.machines.setPaused(id: machine.id, true)
        let answer = try await check(fixture)
        #expect(!answer.canDeploy)
        #expect(answer.blocking.first?.reasons["mini"] == ["builds paused", "Xcode 27.2 not installed"])
        #expect(answer.machines.first?.problems == ["Xcode 27.2 not installed"])
        #expect(answer.machines.first?.waits == ["builds paused"])
    }

    @Test func aDeployToOnlyPausedMachinesQueuesAndWaits() async throws {
        let fixture = try fixture()
        let machine = try addMachine(fixture, "mini", report: report())
        _ = try fixture.server.machines.setPaused(id: machine.id, true)
        let build = try await fixture.server.buildService.deploy(DeployRequest(app: "legilo", workflow: "testflight", ref: "main"))
        try await fixture.server.scheduler.tick()
        for job in build.jobs {
            let waiting = try #require(try fixture.server.builds.job(id: job.id))
            #expect(waiting.status == .queued)
            #expect(waiting.queueNote == "mini: builds paused")
        }
    }

    @Test func aPinnedBuildRunsItsJobsInTurnOnItsMacWithoutANote() async throws {
        let fixture = try fixture()
        let mini = try addMachine(fixture, "mini", report: report())
        _ = try addMachine(fixture, "max", report: report())
        let build = try await fixture.server.buildService.deploy(
            DeployRequest(app: "legilo", workflow: "testflight", ref: "main", machine: "mini"))
        try await fixture.server.scheduler.tick()
        let jobs = try build.jobs.map { try #require(try fixture.server.builds.job(id: $0.id)) }
        // One slot: one job is handed to the mini, the other is next there (they were created at the same moment, so
        // either may be first). The idle max never gets one.
        #expect(Set(jobs.map(\.status)) == [.assigned, .queued])
        #expect(jobs.allSatisfy { $0.machineID == mini.id && $0.queueNote == nil })
    }

    @Test func aPinnedMachineIsJudgedAlone() async throws {
        let fixture = try fixture()
        _ = try addMachine(fixture, "good", report: report())
        _ = try addMachine(fixture, "old", report: report(xcode: "26.1"))
        #expect(try await check(fixture).canDeploy)
        let pinned = try await check(fixture, "workflow=testflight&ref=main&machine=old")
        #expect(!pinned.canDeploy)
        #expect(pinned.machines.map(\.name) == ["old"])
    }

    @Test func checksAtACommitAskTheRepositoryOnceThenNever() async throws {
        let fixture = try fixture()
        _ = try addMachine(fixture, "mini", report: report())
        let commit = fixture.host.state.withLock { $0.commit }
        for _ in 0..<3 {
            #expect(try await check(fixture, "workflow=testflight&commit=\(commit)").canDeploy)
        }
        let state = fixture.host.state.withLock { $0 }
        #expect(state.refs.isEmpty)  // never resolved: the sheet passes the commit it already has
        #expect(state.reads == [WorkflowFile.path])  // read once, then cached per commit
    }

    @Test func aStoredWorkflowNeedsNoRepositoryAtAll() async throws {
        let fixture = try fixture()
        let yaml = fixture.host.state.withLock { $0.files[WorkflowFile.path]! }
        try fixture.server.workflowFiles.set(appID: try #require(try fixture.server.apps.find(slugOrID: "legilo")).id, yaml: yaml)
        let commit = fixture.host.state.withLock { $0.commit }
        _ = try await check(fixture, "workflow=testflight&commit=\(commit)")
        _ = try await check(fixture, "workflow=testflight&commit=\(commit)")
        let state = fixture.host.state.withLock { $0 }
        #expect(state.refs.isEmpty && state.reads.isEmpty)
    }

    @Test func warnsAboutScriptsBeforeTheBuildRuns() async throws {
        let fixture = try fixture()
        _ = try addMachine(fixture, "mini", report: report())
        let app = try #require(try fixture.server.apps.find(slugOrID: "legilo"))
        try fixture.server.variables.set(scope: .app(app.id), name: "SENTRY_ORG", input: VariableInput(value: "acme"))
        fixture.host.state.withLock { state in
            state.tree = RepositoryTree(
                paths: ["ci_scripts", "ci_scripts/ci_post_clone.sh", "ci_scripts/ci_post_xcodebuild.sh", "ci_scripts/nested/x.sh", "README.md"],
                executables: ["ci_scripts/ci_post_xcodebuild.sh"])
            state.files["ci_scripts/ci_post_clone.sh"] = "#!/bin/sh\ncd $CI_PRIMARY_REPOSITORY_PATH\necho \"$SENTRY_DSN\" > dsn\n"
            state.files["ci_scripts/ci_post_xcodebuild.sh"] = "#!/bin/sh\nsentry-cli --org $SENTRY_ORG --auth-token $SENTRY_AUTH_TOKEN\n"
        }
        let commit = fixture.host.state.withLock { $0.commit }

        let first = try await check(fixture, "workflow=testflight&commit=\(commit)")

        #expect(first.canDeploy)
        let check = first
        #expect(check.notices.map(\.code) == ["undefined-variables", "undefined-variables", "script-not-executable"])
        #expect(check.notices[0].message.hasPrefix("ci_scripts/ci_post_clone.sh uses $SENTRY_DSN, which isn’t defined in Hangar"))
        #expect(check.notices[1].message.hasPrefix("ci_scripts/ci_post_xcodebuild.sh uses $SENTRY_AUTH_TOKEN,"))
        #expect(check.notices[2].message.hasPrefix("ci_scripts/ci_post_clone.sh isn’t executable"))

        // Read once per commit, however often the sheet asks.
        _ = try await self.check(fixture, "workflow=testflight&commit=\(commit)")
        let state = fixture.host.state.withLock { $0 }
        #expect(state.treeReads == 1)
        #expect(state.reads.filter { $0.hasPrefix("ci_scripts/") }.sorted() == ["ci_scripts/ci_post_clone.sh", "ci_scripts/ci_post_xcodebuild.sh"])
    }

    /// A variable the deployed workflow does not get counts as undefined, and the notice says where it is set; a
    /// restriction naming a workflow the file does not have is a notice of its own.
    @Test func variablesOfOtherWorkflowsAreUndefinedAndUnknownWorkflowNamesAreFlagged() async throws {
        let fixture = try fixture()
        _ = try addMachine(fixture, "mini", report: report())
        let app = try #require(try fixture.server.apps.find(slugOrID: "legilo"))
        let variables = fixture.server.variables
        try variables.set(scope: .app(app.id), name: "SENTRY_DSN", input: VariableInput(value: "d", workflows: ["beta"]))
        try variables.set(scope: .app(app.id), name: "OLD", input: VariableInput(value: "o", workflows: ["Nightly"]))
        try variables.set(scope: .app(app.id), name: "MIXED", input: VariableInput(value: "m", workflows: ["Gone", "testflight"]))
        let sentry = try variables.createGroup(name: "Sentry")
        try variables.set(scope: .group(sentry.id), name: "SENTRY_AUTH_TOKEN", input: VariableInput(value: "t", isSecret: true))
        try variables.link(appID: app.id, group: "Sentry", workflows: ["testflight"])
        let renamed = try variables.createGroup(name: "Renamed")
        try variables.link(appID: app.id, group: "Renamed", workflows: ["Release"])
        fixture.host.state.withLock { state in
            state.tree = RepositoryTree(paths: ["ci_scripts/ci_post_clone.sh"], executables: ["ci_scripts/ci_post_clone.sh"])
            state.files["ci_scripts/ci_post_clone.sh"] = "#!/bin/sh\necho \"$SENTRY_DSN $SENTRY_AUTH_TOKEN\"\n"
        }
        let commit = fixture.host.state.withLock { $0.commit }

        let testflight = try await check(fixture, "workflow=testflight&commit=\(commit)")
        #expect(testflight.notices.map(\.code) == [
            "undefined-variables", "unknown-workflow-names", "unknown-workflow-names", "unknown-workflow-names",
        ])
        #expect(testflight.notices[0].message
            == "ci_scripts/ci_post_clone.sh uses $SENTRY_DSN, which isn’t defined in Hangar for this workflow (only for “beta”): add it for this workflow too, or the script sees it empty.")
        #expect(testflight.notices[1].message
            == "MIXED is limited to “Gone” and “testflight”, but no workflow is called “Gone”. Edit it under the app’s Environment.")
        #expect(testflight.notices[2].message
            == "OLD is limited to “Nightly”, but no workflow is called that: no build gets this value. Edit it under the app’s Environment.")
        #expect(testflight.notices[3].message
            == "The group “Renamed” is linked for “Release”, but no workflow is called that: no build gets its variables. Edit the link under the app’s Environment.")

        // The beta workflow gets SENTRY_DSN but not the group linked for testflight only.
        let beta = try await check(fixture, "workflow=beta&commit=\(commit)")
        #expect(beta.notices.first?.message
            == "ci_scripts/ci_post_clone.sh uses $SENTRY_AUTH_TOKEN, which isn’t defined in Hangar for this workflow (only for “testflight”): add it for this workflow too, or the script sees it empty.")
    }

    @Test func aRepositoryThatCannotBeReadOnlyMeansNoNotices() async throws {
        let fixture = try fixture()
        _ = try addMachine(fixture, "mini", report: report())
        fixture.host.state.withLock { $0.treeError = .http(status: 500, body: "boom") }
        let check = try await check(fixture)
        #expect(check.canDeploy)
        #expect(check.notices.isEmpty)
    }

    @Test func warnsWhenExternalReviewHasNoBetaAppDescription() async throws {
        let localizations = [ASCBetaAppLocalization(locale: "en-US", description: " ")]
        let fixture = try APIFixture(
            appStoreConnectFactory: { _ in DescriptionASC(localizations: localizations) }, now: { clock })
        try fixture.createApp()
        try fixture.storeASCKey(keyID: "K", issuerID: nil, privateKey: "pem")
        _ = try addMachine(fixture, "mini", report: report())
        fixture.host.state.withLock {
            $0.files[WorkflowFile.path] = """
                version: 1
                workflows:
                  external:
                    project: Legilo.xcodeproj
                    xcode: "27.2"
                    actions:
                      - { scheme: LegiloMobile, platform: ios, export: app-store-connect }
                    post-actions:
                      - testflight: { groups: [Public], submit-for-external-review: true }
                  internal:
                    project: Legilo.xcodeproj
                    xcode: "27.2"
                    actions:
                      - { scheme: LegiloMobile, platform: ios, export: app-store-connect }
                    post-actions:
                      - testflight: { groups: [Internal] }
                """
        }
        let external = try await check(fixture, "workflow=external&ref=main")
        #expect(external.notices.map(\.code) == ["beta-app-description-missing"])
        #expect(external.notices.first?.message.contains("TestFlight › Test Information") == true)
        #expect(try await check(fixture, "workflow=internal&ref=main").notices.isEmpty)
    }

    @Test func aMalformedCommitIsRefused() async throws {
        let fixture = try fixture()
        try await fixture.test { client in
            try await client.execute(uri: "/api/v1/apps/legilo/deploy-check?workflow=testflight&commit=main", method: .get) { response throws in
                #expect(response.status == .badRequest)
            }
        }
    }

    @Test func actionsAreLabelledLikeTheWorkflowAction() {
        let action = WorkflowAction(scheme: "Legilo", platform: .macOS, export: .appStoreConnect)
        #expect(HangarServerApp.label(action) == "\(action.kindLabel) · Legilo")
    }

    /// Names as the wizard allows them, sent the way URLSearchParams (`+` for a space) and encodeURIComponent (`%20`) send them.
    @Test(arguments: [
        ("UX Review Keep", ["UX+Review+Keep", "UX%20Review%20Keep"]),
        ("A+B", ["A%2BB"]),
        ("R&D", ["R%26D"]),
        ("Wydanie łódź", ["Wydanie+%C5%82%C3%B3d%C5%BA", "Wydanie%20%C5%82%C3%B3d%C5%BA"]),
    ])
    func aWorkflowNameIsReadAsAFormEncodesIt(name: String, encodings: [String]) async throws {
        let fixture = try fixture()
        let yaml = testWorkflow.replacingOccurrences(of: "  ci:", with: "  \"\(name)\":")
        fixture.host.state.withLock { $0.files[WorkflowFile.path] = yaml }
        _ = try addMachine(fixture, "mini", report: report())
        for encoded in encodings {
            #expect(try await check(fixture, "workflow=\(encoded)&ref=main").canDeploy, "\(encoded)")
        }
    }

    @Test func anUnknownWorkflowIsAnError() async throws {
        let fixture = try fixture()
        try await fixture.test { client in
            try await client.execute(uri: "/api/v1/apps/legilo/deploy-check?workflow=nope&ref=main", method: .get) { response throws in
                #expect(try decode(APIError.self, response).code == "workflow_not_found")
            }
        }
    }
}
