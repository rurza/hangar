import Clocks
import Foundation
import HangarAppStoreConnect
import HangarCore
import Synchronization
import Testing

@testable import HangarWorker

/// Scripted App Store Connect: each `builds` call returns the next scripted list (the last one repeats) and every call
/// is recorded.
private final class FakeAppStoreConnect: AppStoreConnectClient {
    enum Call: Equatable {
        case builds(appID: String, version: String?)
        case betaGroups
        case addBuild(buildID: String, groupID: String)
        case setWhatToTest(buildID: String, locale: String, text: String)
        case submitForBetaReview(buildID: String)
        case isSubmittedForBetaReview(buildID: String)
    }

    /// What happens to a request about a group, What to Test or the review.
    enum Failure {
        case refusal(any Error & Sendable)
        /// App Store Connect does what was asked, but its answer never arrives.
        case lostAnswer
    }

    private struct State {
        var polls: [[ASCBuild]]
        var pollErrors: [any Error & Sendable]
        var calls: [Call] = []
        var unseenBuildRefusals: Int
        var failures: [Failure?]
        var isSubmitted = false
    }

    private let state: Mutex<State>
    private let groups: [ASCBetaGroup]
    private let addBuildError: ASCError?
    private let reviewError: ASCError?
    private let uploads: [ASCBuildUpload]

    /// The first polls throw `pollErrors`, in order, before `polls` are answered. The first requests after them meet
    /// `failures`, in order (nil: answered).
    init(
        polls: [[ASCBuild]], pollErrors: [any Error & Sendable] = [], groups: [ASCBetaGroup] = [],
        addBuildError: ASCError? = nil, reviewError: ASCError? = nil, uploads: [ASCBuildUpload] = [],
        unseenBuildRefusals: Int = 0, failures: [Failure?] = []
    ) {
        state = Mutex(State(
            polls: polls, pollErrors: pollErrors, unseenBuildRefusals: unseenBuildRefusals, failures: failures))
        self.uploads = uploads
        self.groups = groups
        self.addBuildError = addBuildError
        self.reviewError = reviewError
    }

    var calls: [Call] { state.withLock { $0.calls } }

    /// What App Store Connect answers about a build it lists as VALID but does not know elsewhere yet.
    static func unseenBuild(_ id: String) -> ASCError {
        .http(status: 404, body: #"{"errors":[{"status":"404","code":"NOT_FOUND","detail":"There is no resource of type 'builds' with id '"# + id + #"'"}]}"#)
    }
    var pollCount: Int { calls.filter { if case .builds = $0 { true } else { false } }.count }

    func builds(appID: String, version: String?) async throws -> [ASCBuild] {
        try state.withLock {
            $0.calls.append(.builds(appID: appID, version: version))
            if !$0.pollErrors.isEmpty { throw $0.pollErrors.removeFirst() }
            return $0.polls.count > 1 ? $0.polls.removeFirst() : ($0.polls.first ?? [])
        }
    }

    func xcodeCloudRunNumbers(appID: String) async throws -> [Int] { [] }

    func buildUploads(appID: String, version: String) async throws -> [ASCBuildUpload] {
        uploads.filter { $0.version == version }
    }

    func apps() async throws -> [ASCApp] { [] }
    func appIconURL(appID: String) async throws -> String? { nil }

    func betaGroups(appID: String) async throws -> [ASCBetaGroup] {
        state.withLock { $0.calls.append(.betaGroups) }
        try failNext()
        return groups
    }

    func addBuild(_ buildID: String, toBetaGroup groupID: String) async throws {
        try record(.addBuild(buildID: buildID, groupID: groupID), about: buildID)
        if let addBuildError { throw addBuildError }
    }

    func setWhatToTest(buildID: String, locale: String, text: String) async throws {
        try record(.setWhatToTest(buildID: buildID, locale: locale, text: text), about: buildID)
    }

    func createBetaGroup(appID: String, name: String, internal isInternal: Bool) async throws -> ASCBetaGroup {
        ASCBetaGroup(id: "new", name: name, isInternal: isInternal)
    }

    func submitForBetaReview(buildID: String) async throws {
        state.withLock {
            if case .lostAnswer?? = $0.failures.first { $0.isSubmitted = true }
        }
        try record(.submitForBetaReview(buildID: buildID), about: buildID)
        if let reviewError { throw reviewError }
    }

    func isSubmittedForBetaReview(buildID: String) async throws -> Bool {
        state.withLock {
            $0.calls.append(.isSubmittedForBetaReview(buildID: buildID))
            return $0.isSubmitted
        }
    }

    private func failNext() throws {
        switch state.withLock({ $0.failures.isEmpty ? nil : $0.failures.removeFirst() }) {
        case .refusal(let error): throw error
        case .lostAnswer: throw URLError(.networkConnectionLost)
        case nil: break
        }
    }

    /// Records a call about a build, refused as "no such build" while `unseenBuildRefusals` lasts.
    private func record(_ call: Call, about buildID: String) throws {
        let unseen = state.withLock {
            $0.calls.append(call)
            guard $0.unseenBuildRefusals > 0 else { return false }
            $0.unseenBuildRefusals -= 1
            return true
        }
        if unseen { throw Self.unseenBuild(buildID) }
        try failNext()
    }
}

/// Every stage list a run reported, in order.
private final class StageLog: Sendable {
    private let lists = Mutex<[[StepStage]]>([])
    var all: [[StepStage]] { lists.withLock { $0 } }
    @Sendable func append(_ stages: [StepStage]) async { lists.withLock { $0.append(stages) } }
}

@Suite(.timeLimit(.minutes(1))) struct TestFlightActionTests {
    private static let key = ASCKeyArguments(keyPath: "/k.p8", keyID: "K", issuerID: "I")

    private struct Fixture {
        let directory: String
        let layout: WorkspaceLayout
        let runner = RecordingProcessRunner()
        /// Sleeps return at once and move `now` on by the time slept, so a test never waits for real.
        let clock = Clocks.ImmediateClock<Duration>()
        let start: Clocks.ImmediateClock<Duration>.Instant
        let log = LineSink()

        init() throws {
            start = clock.now
            directory = TestScratch.directory("tf").path
            layout = WorkspaceLayout(dataDirectory: directory, appSlug: "demo", jobID: UUID())
            try FileManager.default.createDirectory(atPath: layout.jobDirectory, withIntermediateDirectories: true)
        }

        func context(
            client: (any AppStoreConnectClient)?, key: ASCKeyArguments? = TestFlightActionTests.key,
            platform: Platform = .iOS, projectDirectory: String = ".", teamID: String? = nil,
            reportStages: @escaping @Sendable ([StepStage]) async -> Void = { _ in }
        ) -> PostActionContext {
            PostActionContext(
                app: App(
                    id: UUID(), slug: "demo", name: "Demo", repoURL: "https://example.com/demo.git",
                    appStoreConnectAppID: "1234", createdAt: Date(timeIntervalSince1970: 0)),
                action: WorkflowAction(scheme: "Demo", platform: platform, export: .appStoreConnect),
                buildNumber: 311, archivePath: layout.archive(scheme: "Demo"), exportedArtifactPath: nil,
                repository: directory + "/repo", projectDirectory: projectDirectory, environment: [:],
                layout: layout, developerDir: "/Xcode", teamID: teamID, key: key, appStoreConnect: client, runner: runner,
                clock: clock, log: log.append, reportStages: reportStages)
        }

        func run(_ settings: TestFlightSettings, _ context: PostActionContext) async -> Result<PostActionOutput, any Error> {
            do { return .success(try await TestFlightAction(settings: settings).run(context)) } catch { return .failure(error) }
        }

        /// How long the action slept on the clock.
        var slept: Duration { start.duration(to: clock.now) }

        func writeWhatToTest(_ name: String, _ text: String, in project: String = "repo") throws {
            let folder = directory + "/" + project + "/TestFlight"
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            try text.write(toFile: folder + "/" + name, atomically: true, encoding: .utf8)
        }
    }

    private func build(
        _ id: String, _ state: String, platform: String? = "IOS", version: String = "311"
    ) -> ASCBuild {
        ASCBuild(id: id, version: version, processingState: state, platform: platform, uploadedDate: nil)
    }

    @Test func uploadsThenWaitsUntilValid() async throws {
        let fixture = try Fixture()
        let client = FakeAppStoreConnect(
            polls: [[build("b1", "PROCESSING")], [build("b1", "PROCESSING")], [build("b1", "VALID")]],
            groups: [ASCBetaGroup(id: "g1", name: "Internal", isInternal: true)])
        var settings = TestFlightSettings()
        settings.groups = ["Internal"]
        let output = try await fixture.run(settings, fixture.context(client: client)).get()

        #expect(client.pollCount == 3)
        #expect(client.calls.first == .builds(appID: "1234", version: "311"))
        // Two 30 s sleeps.
        #expect(fixture.slept == .seconds(60))
        #expect(output.summary == "Build 311 (iOS) is VALID in TestFlight; groups: Internal")
        #expect(output.outputs == ["testflight.buildID": "b1", "testflight.processingState": "VALID"])
        #expect(client.calls.contains(.addBuild(buildID: "b1", groupID: "g1")))

        let command = try #require(fixture.runner.commands.first)
        #expect(command.arguments.contains("-exportOptionsPlist"))
        #expect(command.arguments.contains("-exportArchive"))
        let plist = try PropertyListSerialization.propertyList(
            from: Data(contentsOf: URL(fileURLWithPath: fixture.layout.upload + "/ExportOptions.plist")), format: nil)
        #expect((plist as? [String: Any])?["destination"] as? String == "upload")
    }

    @Test func aPassingPollFailureIsAskedAgain() async throws {
        let fixture = try Fixture()
        let client = FakeAppStoreConnect(
            polls: [[build("b1", "VALID")]],
            pollErrors: [URLError(.timedOut), ASCError.http(status: 503, body: "")])
        let output = try await fixture.run(TestFlightSettings(), fixture.context(client: client)).get()
        #expect(client.pollCount == 3)
        #expect(output.summary == "Build 311 (iOS) is VALID in TestFlight; groups: none")
        #expect(fixture.log.all.contains { $0.hasPrefix("TestFlight processing: could not ask App Store Connect") })
    }

    @Test func aRefusedPollStillFails() async throws {
        let fixture = try Fixture()
        let client = FakeAppStoreConnect(polls: [[build("b1", "VALID")]], pollErrors: [ASCError.http(status: 403, body: "")])
        let result = await fixture.run(TestFlightSettings(), fixture.context(client: client))
        #expect(throws: ASCError.http(status: 403, body: "")) { try result.get() }
    }

    // MARK: A refused key and lost answers after the upload

    static let refusedKey = ASCError.http(status: 401, body: #"{"errors":[{"status":"401","code":"NOT_AUTHORIZED","detail":"Provide a properly configured and signed bearer token"}]}"#)
    static let refusedKeyReason =
        "App Store Connect refused Hangar's key (HTTP 401), even after it was asked again: check the key in Settings › App Store Connect. The build is already uploaded."

    /// App Store Connect now and then refuses a key that works before and after.
    @Test func aKeyRefusedOnceWhileProcessingIsAskedAgain() async throws {
        let fixture = try Fixture()
        let client = FakeAppStoreConnect(
            polls: [[build("b1", "VALID")]], pollErrors: [Self.refusedKey])
        let output = try await fixture.run(TestFlightSettings(), fixture.context(client: client)).get()
        #expect(output.summary == "Build 311 (iOS) is VALID in TestFlight; groups: none")
        #expect(output.warnings.isEmpty)
        #expect(fixture.runner.commands.count == 1, "uploaded once")
    }

    @Test func aKeyThatStaysRefusedWhileProcessingFailsWithTheReasonAfterABoundedTime() async throws {
        let fixture = try Fixture()
        let client = FakeAppStoreConnect(polls: [], pollErrors: Array(repeating: Self.refusedKey, count: 100))
        let reported = StageLog()
        let result = await fixture.run(TestFlightSettings(), fixture.context(client: client, reportStages: reported.append))
        let error = #expect(throws: TestFlightError.self) { try result.get() }
        #expect(error?.description == Self.refusedKeyReason)
        // 5, 15 and 30 s.
        #expect(client.pollCount == 4 && fixture.slept == .seconds(50))
        #expect(reported.all.last?.first { $0.name == "Processing" } == StepStage(name: "Processing", status: .failed, detail: Self.refusedKeyReason))
    }

    /// Every request after processing meets a 401, a 503 and a lost answer in turn, and all of it still happens.
    @Test func theStepsAfterProcessingAreAskedAgain() async throws {
        let fixture = try Fixture()
        try fixture.writeWhatToTest("WhatToTest.en-US.txt", "Try it")
        let failures: [FakeAppStoreConnect.Failure?] = [
            .refusal(Self.refusedKey), .refusal(ASCError.http(status: 503, body: "")), .lostAnswer, nil,
        ]
        let client = FakeAppStoreConnect(
            polls: [[build("b1", "VALID")]], groups: [ASCBetaGroup(id: "g1", name: "Website", isInternal: false)],
            failures: failures + failures + failures + failures)
        var settings = TestFlightSettings()
        settings.groups = ["Website"]
        settings.submitForExternalReview = true
        let output = try await fixture.run(settings, fixture.context(client: client)).get()
        #expect(output.stages?.map(\.status) == [.succeeded, .succeeded, .succeeded, .succeeded, .succeeded], "\(output)")
        #expect(output.warnings.isEmpty)
        // The review whose answer was lost was submitted: it is found, not submitted a second time.
        #expect(client.calls.filter { $0 == .submitForBetaReview(buildID: "b1") }.count == 3)
        #expect(client.calls.last == .isSubmittedForBetaReview(buildID: "b1"))
    }

    /// The build is in TestFlight by now, so the job still succeeds; the wait is one for the whole run, not one per step.
    @Test func aKeyThatStaysRefusedAfterProcessingIsAWarningWithTheReason() async throws {
        let fixture = try Fixture()
        let client = FakeAppStoreConnect(
            polls: [[build("b1", "VALID")]], failures: Array(repeating: .refusal(Self.refusedKey), count: 100))
        var settings = TestFlightSettings()
        settings.groups = ["Website"]
        settings.submitForExternalReview = true
        let output = try await fixture.run(settings, fixture.context(client: client)).get()
        #expect(output.warnings == [
            "Groups: could not list the TestFlight groups: \(Self.refusedKeyReason)", "Beta review: \(Self.refusedKeyReason)",
        ])
        #expect(fixture.slept == .seconds(50))
    }

    @Test func failedProcessingThrows() async throws {
        let fixture = try Fixture()
        let client = FakeAppStoreConnect(polls: [[build("b1", "PROCESSING")], [build("b1", "INVALID")]])
        let result = await fixture.run(TestFlightSettings(), fixture.context(client: client))
        #expect(throws: TestFlightError.processingFailed(state: "INVALID")) { try result.get() }
    }

    /// The upload went through, so a slow App Store Connect is a warning: the build still appears in TestFlight.
    @Test func stillProcessingAfterTheConfiguredMinutesIsAWarning() async throws {
        let fixture = try Fixture()
        let client = FakeAppStoreConnect(polls: [[build("b1", "PROCESSING")]])
        var settings = TestFlightSettings()
        settings.processingTimeoutMinutes = 1
        let output = try await fixture.run(settings, fixture.context(client: client)).get()
        #expect(client.pollCount == 3)
        #expect(output.warnings == ["Processing: The build was still processing after 1 minutes"])
        #expect(output.stages?.first { $0.name == "Processing" }?.status == .warning)
    }

    /// Velum 21 (macOS): App Store Connect refused the upload (ITMS-90284), so it never listed a build, and the step
    /// waited out its hour and ended with a warning. Its upload says it failed, and why.
    @Test func aRefusedUploadFailsWithAppStoreConnectsReasons() async throws {
        let fixture = try Fixture()
        let refused = ASCBuildUpload(
            version: "311", platform: "IOS", state: "FAILED",
            errors: [ASCBuildUpload.Issue(code: "90284", description: "Invalid Code Signing. The executable 'Demo.app/Kit.bundle' must be signed with the certificate that is contained in the provisioning profile.")])
        // Another platform's upload of the same number went through; this one's did not.
        let other = ASCBuildUpload(version: "311", platform: "MAC_OS", state: "COMPLETE")
        let client = FakeAppStoreConnect(polls: [[]], uploads: [other, refused])
        let result = await fixture.run(TestFlightSettings(), fixture.context(client: client))
        #expect(throws: TestFlightError.uploadRejected(issues: [
            "ITMS-90284: Invalid Code Signing. The executable 'Demo.app/Kit.bundle' must be signed with the certificate that is contained in the provisioning profile.",
        ])) { try result.get() }
        #expect(client.pollCount == 1)
    }

    @Test func notYetListedCountsAsProcessing() async throws {
        let fixture = try Fixture()
        let client = FakeAppStoreConnect(polls: [[], [build("b1", "VALID")]])
        let output = try await fixture.run(TestFlightSettings(), fixture.context(client: client)).get()
        #expect(client.pollCount == 2)
        #expect(output.summary == "Build 311 (iOS) is VALID in TestFlight; groups: none")
        #expect(fixture.log.all.contains("TestFlight processing: not listed yet"))
    }

    @Test func filtersByPlatformAndVersion() async throws {
        let fixture = try Fixture()
        let client = FakeAppStoreConnect(polls: [
            [
                build("mac", "VALID", platform: "MAC_OS"), build("old", "VALID", version: "310"),
                build("ios", "VALID", platform: "IOS"),
            ]
        ])
        let output = try await fixture.run(TestFlightSettings(), fixture.context(client: client)).get()
        #expect(output.outputs["testflight.buildID"] == "ios")
    }

    @Test func unknownGroupIsAWarningAndTheOthersAreStillAdded() async throws {
        let fixture = try Fixture()
        let client = FakeAppStoreConnect(
            polls: [[build("b1", "VALID")]],
            groups: [
                ASCBetaGroup(id: "g2", name: "Testers", isInternal: false),
                ASCBetaGroup(id: "g1", name: "Internal", isInternal: true),
            ])
        var settings = TestFlightSettings()
        settings.groups = ["Internal", "internal"]
        let output = try await fixture.run(settings, fixture.context(client: client)).get()
        #expect(output.warnings == [
            "Groups: " + TestFlightError.unknownGroup(name: "internal", available: ["Internal", "Testers"]).description
        ])
        #expect(client.calls.contains(.addBuild(buildID: "b1", groupID: "g1")))
        #expect(output.stages?.first { $0.name == "Groups" }?.status == .warning)
    }

    @Test func groupThatGetsEveryBuildIsNotAssigned() async throws {
        let fixture = try Fixture()
        let client = FakeAppStoreConnect(
            polls: [[build("b1", "VALID")]],
            groups: [
                ASCBetaGroup(id: "g1", name: "Internal", isInternal: true, receivesEveryBuild: true),
                ASCBetaGroup(id: "g2", name: "QA", isInternal: true),
            ])
        var settings = TestFlightSettings()
        settings.groups = ["Internal", "QA"]
        let output = try await fixture.run(settings, fixture.context(client: client)).get()
        #expect(!client.calls.contains(.addBuild(buildID: "b1", groupID: "g1")))
        #expect(client.calls.contains(.addBuild(buildID: "b1", groupID: "g2")))
        #expect(output.warnings.isEmpty)
        #expect(fixture.log.all.contains("TestFlight group Internal receives every build automatically; not adding it"))
        let groups = try #require(output.stages?.first { $0.name == "Groups" })
        #expect(groups == StepStage(name: "Groups", status: .succeeded, detail: "Added to QA; Internal gets every build automatically"))
    }

    @Test func refusalsAfterTheUploadAreWarningsNotFailures() async throws {
        let fixture = try Fixture()
        let refusal = ASCError.http(status: 422, body: #"{"errors":[{"title":"x","detail":"Cannot add internal group to a build."}]}"#)
        let review = ASCError.http(
            status: 422, body: #"{"errors":[{"detail":"Beta App Description is required to submit a build for external testing."}]}"#)
        let client = FakeAppStoreConnect(
            polls: [[build("b1", "VALID")]],
            groups: [ASCBetaGroup(id: "g1", name: "Internal", isInternal: true)],
            addBuildError: refusal, reviewError: review)
        try fixture.writeWhatToTest("WhatToTest.en-US.txt", "Changes")
        var settings = TestFlightSettings()
        settings.groups = ["Internal"]
        settings.submitForExternalReview = true
        let reported = StageLog()
        let output = try await fixture.run(settings, fixture.context(client: client, reportStages: reported.append)).get()
        #expect(output.warnings == [
            "Groups: could not add the build to Internal: Cannot add internal group to a build.",
            "Beta review: Beta App Description is required to submit a build for external testing.",
        ])
        #expect(output.stages?.map(\.name) == ["Upload", "Processing", "Groups", "What to Test", "Beta review"])
        #expect(output.stages?.map(\.status) == [.succeeded, .succeeded, .warning, .succeeded, .warning])
        #expect(output.outputs["testflight.buildID"] == "b1")
        // A refusal is final at once.
        #expect(fixture.slept == .zero)
        // Progress went out as it happened: the upload was reported running before anything else finished.
        #expect(reported.all.first?.first == StepStage(name: "Upload", status: .running))
        #expect(reported.all.last == output.stages)
    }

    @Test func aBuildAppStoreConnectDoesNotKnowYetIsAddedAgain() async throws {
        let fixture = try Fixture()
        let client = FakeAppStoreConnect(
            polls: [[build("b1", "VALID")]], groups: [ASCBetaGroup(id: "g1", name: "Website", isInternal: false)],
            unseenBuildRefusals: 2)
        var settings = TestFlightSettings()
        settings.groups = ["Website"]
        let output = try await fixture.run(settings, fixture.context(client: client)).get()
        #expect(client.calls.filter { $0 == .addBuild(buildID: "b1", groupID: "g1") }.count == 3)
        #expect(output.warnings.isEmpty)
        #expect(output.stages?.first { $0.name == "Groups" }?.status == .succeeded)
    }

    @Test func aBuildAppStoreConnectNeverKnowsIsAWarningInTheEnd() async throws {
        let fixture = try Fixture()
        let client = FakeAppStoreConnect(
            polls: [[build("b1", "VALID")]], groups: [ASCBetaGroup(id: "g1", name: "Website", isInternal: false)],
            unseenBuildRefusals: .max)
        var settings = TestFlightSettings()
        settings.groups = ["Website"]
        let output = try await fixture.run(settings, fixture.context(client: client)).get()
        #expect(client.calls.filter { $0 == .addBuild(buildID: "b1", groupID: "g1") }.count == TestFlightAction.unseenBuildRetries + 1)
        #expect(output.warnings == ["Groups: could not add the build to Website: There is no resource of type 'builds' with id 'b1'"])
    }

    @Test func everyCallAboutTheBuildIsAskedAgainEvery15sWhileAppStoreConnectDoesNotKnowIt() async throws {
        let fixture = try Fixture()
        try fixture.writeWhatToTest("WhatToTest.en-US.txt", "Try it")
        let client = FakeAppStoreConnect(polls: [[build("b1", "VALID")]], unseenBuildRefusals: 2)
        var settings = TestFlightSettings()
        settings.submitForExternalReview = true
        let output = try await fixture.run(settings, fixture.context(client: client)).get()
        #expect(client.calls.filter { $0 == .setWhatToTest(buildID: "b1", locale: "en-US", text: "Try it") }.count == 3)
        #expect(client.calls.filter { $0 == .submitForBetaReview(buildID: "b1") }.count == 1)
        #expect(fixture.slept == .seconds(30))
        #expect(output.warnings.isEmpty)
    }

    @Test func theBetaReviewIsSubmittedAgainWhileAppStoreConnectDoesNotKnowTheBuild() async throws {
        let fixture = try Fixture()
        let client = FakeAppStoreConnect(polls: [[build("b1", "VALID")]], unseenBuildRefusals: 1)
        var settings = TestFlightSettings()
        settings.whatToTest = false
        settings.submitForExternalReview = true
        let output = try await fixture.run(settings, fixture.context(client: client)).get()
        #expect(client.calls.filter { $0 == .submitForBetaReview(buildID: "b1") }.count == 2)
        #expect(fixture.slept == .seconds(15))
        #expect(output.warnings.isEmpty)
    }

    @Test func theThreeMinutesOfWaitingForTheBuildAreSharedByTheWholeRun() async throws {
        let fixture = try Fixture()
        let client = FakeAppStoreConnect(
            polls: [[build("b1", "VALID")]],
            groups: [ASCBetaGroup(id: "g1", name: "Website", isInternal: false), ASCBetaGroup(id: "g2", name: "Friends", isInternal: false)],
            unseenBuildRefusals: .max)
        var settings = TestFlightSettings()
        settings.groups = ["Website", "Friends"]
        settings.whatToTest = false
        settings.submitForExternalReview = true
        let output = try await fixture.run(settings, fixture.context(client: client)).get()
        #expect(fixture.slept == .seconds(180))
        #expect(client.calls.filter { $0 == .addBuild(buildID: "b1", groupID: "g1") }.count == TestFlightAction.unseenBuildRetries + 1)
        #expect(client.calls.filter { $0 == .addBuild(buildID: "b1", groupID: "g2") }.count == 1)
        #expect(client.calls.filter { $0 == .submitForBetaReview(buildID: "b1") }.count == 1)
        #expect(output.warnings.count == 3)
    }

    @Test func aFailedUploadMarksItsStageAndFails() async throws {
        let fixture = try Fixture()
        fixture.runner.script({ $0.arguments.contains("-exportArchive") }, lines: [], exitCode: 70)
        let reported = StageLog()
        let result = await fixture.run(TestFlightSettings(), fixture.context(client: FakeAppStoreConnect(polls: []), reportStages: reported.append))
        #expect(throws: (any Error).self) { try result.get() }
        #expect(reported.all.last?.first?.status == .failed)
    }

    @Test func readsWhatToTestPerLocale() async throws {
        let fixture = try Fixture()
        try fixture.writeWhatToTest("WhatToTest.pl.txt", "Zmiany\n")
        try fixture.writeWhatToTest("WhatToTest.en-US.txt", "Changes\n\n")
        try fixture.writeWhatToTest("notes.txt", "ignored")
        let client = FakeAppStoreConnect(polls: [[build("b1", "VALID")]])
        _ = try await fixture.run(TestFlightSettings(), fixture.context(client: client)).get()
        let texts = client.calls.filter { if case .setWhatToTest = $0 { true } else { false } }
        #expect(texts == [
            .setWhatToTest(buildID: "b1", locale: "en-US", text: "Changes"),
            .setWhatToTest(buildID: "b1", locale: "pl", text: "Zmiany"),
        ])
    }

    @Test func readsWhatToTestFromProjectDirectory() async throws {
        let fixture = try Fixture()
        try fixture.writeWhatToTest("WhatToTest.en-US.txt", "Nested", in: "repo/App")
        let client = FakeAppStoreConnect(polls: [[build("b1", "VALID")]])
        _ = try await fixture.run(TestFlightSettings(), fixture.context(client: client, projectDirectory: "App")).get()
        #expect(client.calls.contains(.setWhatToTest(buildID: "b1", locale: "en-US", text: "Nested")))
    }

    @Test func missingWhatToTestFilesAreSkippedAndDisabledSkipsReading() async throws {
        let fixture = try Fixture()
        let client = FakeAppStoreConnect(polls: [[build("b1", "VALID")]])
        _ = try await fixture.run(TestFlightSettings(), fixture.context(client: client)).get()
        #expect(fixture.log.all.contains("no TestFlight/WhatToTest.*.txt; skipping"))

        try fixture.writeWhatToTest("WhatToTest.pl.txt", "Zmiany")
        var settings = TestFlightSettings()
        settings.whatToTest = false
        _ = try await fixture.run(settings, fixture.context(client: client)).get()
        #expect(!client.calls.contains { if case .setWhatToTest = $0 { true } else { false } })
    }

    @Test func submitsForBetaReviewWhenAsked() async throws {
        let fixture = try Fixture()
        let client = FakeAppStoreConnect(polls: [[build("b1", "VALID")]])
        var settings = TestFlightSettings()
        settings.submitForExternalReview = true
        _ = try await fixture.run(settings, fixture.context(client: client)).get()
        #expect(client.calls.last == .submitForBetaReview(buildID: "b1"))
    }

    @Test func noWaitFinishesAfterUpload() async throws {
        let fixture = try Fixture()
        let client = FakeAppStoreConnect(polls: [[build("b1", "VALID")]])
        var settings = TestFlightSettings()
        settings.waitForProcessing = false
        settings.groups = ["Internal"]
        // No client needed: nothing after the upload runs.
        let output = try await fixture.run(settings, fixture.context(client: nil)).get()
        #expect(client.calls.isEmpty)
        #expect(fixture.runner.commands.count == 1)
        #expect(output.summary == "Build 311 (iOS) was accepted by App Store Connect; not waiting for processing")
        #expect(output.outputs.isEmpty)
        #expect(fixture.log.all.contains("not waiting for processing; skipping groups, What to Test and beta review"))
    }

    @Test func uploadsWithoutKeyArgumentsForIndividualKey() async throws {
        let fixture = try Fixture()
        let client = FakeAppStoreConnect(polls: [[build("b1", "VALID")]])
        let output = try await fixture.run(TestFlightSettings(), fixture.context(client: client, key: nil)).get()
        #expect(output.outputs["testflight.processingState"] == "VALID")
        let upload = try #require(fixture.runner.commands.first)
        #expect(upload.arguments.contains("-exportArchive"))
        #expect(upload.arguments.last == "-allowProvisioningUpdates")
        #expect(!upload.arguments.contains { $0.hasPrefix("-authenticationKey") })
    }

    @Test func missingKeyAndClientThrowsNotConfigured() async throws {
        let fixture = try Fixture()
        var settings = TestFlightSettings()
        settings.waitForProcessing = false
        let neither = await fixture.run(settings, fixture.context(client: nil, key: nil))
        #expect(throws: TestFlightError.appStoreConnectNotConfigured) { try neither.get() }
        #expect(fixture.runner.commands.isEmpty)
    }

    @Test func missingClientThrowsNotConfigured() async throws {
        let fixture = try Fixture()
        let noClient = await fixture.run(TestFlightSettings(), fixture.context(client: nil))
        #expect(throws: TestFlightError.appStoreConnectNotConfigured) { try noClient.get() }
        // Fails before the irreversible upload.
        #expect(fixture.runner.commands.isEmpty)
    }

    @Test func uploadPlistCarriesTheTeamOnlyWhenSet() async throws {
        func team(_ teamID: String?) async throws -> String? {
            let fixture = try Fixture()
            var settings = TestFlightSettings()
            settings.waitForProcessing = false
            _ = try await fixture.run(settings, fixture.context(client: nil, teamID: teamID)).get()
            let plist = try PropertyListSerialization.propertyList(
                from: Data(contentsOf: URL(fileURLWithPath: fixture.layout.upload + "/ExportOptions.plist")), format: nil)
            return (plist as? [String: Any])?["teamID"] as? String
        }
        #expect(try await team("ABCDE12345") == "ABCDE12345")
        #expect(try await team(nil) == nil)
    }

    @Test func registryBuildsTestFlightFromSpec() async throws {
        let action = try PostActionRegistry.make(
            PostActionSpec(name: "testflight", settings: ["wait-for-processing": .bool(false)]))
        #expect(action.name == "testflight")
        let fixture = try Fixture()
        let output = try await action.run(fixture.context(client: nil))
        #expect(output.summary.contains("not waiting for processing"))

        #expect(throws: PostActionError.unknownAction(name: "nope")) {
            try PostActionRegistry.make(PostActionSpec(name: "nope"))
        }
        #expect(throws: WorkflowFileError.self) {
            try PostActionRegistry.make(PostActionSpec(name: "testflight", settings: ["bogus": .bool(true)]))
        }
    }
}
