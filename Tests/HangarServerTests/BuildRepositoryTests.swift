import Foundation
import GRDB
import HangarCore
import Testing

@testable import HangarServer

@Suite struct BuildRepositoryTests {
    let database: HangarServer.Database
    let builds: BuildRepository
    let app: App

    init() throws {
        database = try HangarServer.Database(path: ":memory:")
        try database.migrate()
        builds = BuildRepository(database: database)
        app = try AppRepository(database: database).create(
            CreateAppRequest(name: "Demo", repoURL: "https://example.com/r.git", appStoreConnectAppID: "1"))
    }

    let workflow = Workflow(
        project: "App.xcodeproj", xcode: "27.2", tools: ["xcodegen"],
        actions: [WorkflowAction(scheme: "App", platform: .iOS, export: .appStoreConnect)])

    func makeBuild(number: Int = 1, jobCount: Int = 1) -> Build {
        let id = UUID()
        let now = Date(timeIntervalSince1970: 1_800_000_000.5)
        let jobs = (0..<jobCount).map { _ in
            Job(
                id: UUID(), buildID: id, action: WorkflowAction(scheme: "App", platform: .iOS, export: .appStoreConnect),
                status: .queued, createdAt: now)
        }
        return Build(
            id: id, appID: app.id, workflow: "release", ref: "main", commit: "abc", buildNumber: number,
            status: .queued, createdAt: now, jobs: jobs)
    }

    @Test func insertRoundTrips() throws {
        let build = makeBuild(jobCount: 2)
        try builds.insert(build, workflow: workflow)
        #expect(try builds.build(id: build.id) == build)
        #expect(try builds.builds(appID: app.id, limit: 10) == [build])
        #expect(try builds.builds(appID: nil, limit: 10) == [build])
        #expect(try builds.inFlight(appID: app.id))
        #expect(try builds.jobs(status: [.queued]).count == 2)
    }

    @Test func assignIsAtomic() throws {
        let build = makeBuild()
        try builds.insert(build, workflow: workflow)
        let job = build.jobs[0].id
        let first = try builds.assign(jobID: job, to: UUID(), at: Date())
        let second = try builds.assign(jobID: job, to: UUID(), at: Date())
        #expect([first, second].filter { $0 }.count == 1)
        #expect(try builds.job(id: job)?.status == .assigned)
        try builds.unassign(jobID: job)
        #expect(try builds.job(id: job)?.status == .queued)
        #expect(try builds.job(id: job)?.machineID == nil)
    }

    @Test func unassignKeepsAPinnedJobOnItsMac() throws {
        let mini = UUID()
        var build = makeBuild()
        build.pinnedMachineID = mini
        build.jobs[0].machineID = mini
        try builds.insert(build, workflow: workflow)
        let job = build.jobs[0].id
        #expect(try builds.assign(jobID: job, to: mini, at: Date()))
        #expect(try builds.unassign(jobID: job))
        let requeued = try #require(try builds.job(id: job))
        #expect(requeued.status == .queued && requeued.machineID == mini)
    }

    @Test func refreshBuildStatusDerives() throws {
        let build = makeBuild()
        try builds.insert(build, workflow: workflow)
        let job = build.jobs[0].id
        let start = Date(timeIntervalSince1970: 1_800_000_100)
        try builds.setJobStatus(id: job, status: .running, at: start)
        #expect(try builds.refreshBuildStatus(buildID: build.id).status == .running)
        #expect(try builds.build(id: build.id)?.finishedAt == nil)

        let end = Date(timeIntervalSince1970: 1_800_000_200)
        try builds.setJobStatus(id: job, status: .failed, at: end, failureReason: "boom")
        let refreshed = try builds.refreshBuildStatus(buildID: build.id)
        #expect(refreshed.status == .failed)
        #expect(refreshed.finishedAt == end)
        #expect(refreshed.jobs[0].failureReason == "boom")
        #expect(refreshed.jobs[0].startedAt == start)
        #expect(!(try builds.inFlight(appID: app.id)))
    }

    @Test func upsertStepKeepsOrderAndStampsTimes() throws {
        let build = makeBuild()
        try builds.insert(build, workflow: workflow)
        let job = build.jobs[0].id
        let t1 = Date(timeIntervalSince1970: 1_800_000_001)
        let t2 = Date(timeIntervalSince1970: 1_800_000_002)
        try builds.upsertStep(jobID: job, StepUpdate(name: "checkout", status: .running, at: t1))
        try builds.upsertStep(jobID: job, StepUpdate(name: "archive", status: .pending, at: t1))
        try builds.upsertStep(jobID: job, StepUpdate(name: "checkout", status: .succeeded, at: t2))
        #expect(try builds.job(id: job)?.steps == [
            StepRecord(name: "checkout", status: .succeeded, startedAt: t1, finishedAt: t2),
            StepRecord(name: "archive", status: .pending),
        ])
        try builds.setOutputs(jobID: job, ["ipa": "/x.ipa"])
        try builds.setQueueNote(jobID: job, note: "waiting")
        let loaded = try #require(try builds.job(id: job))
        #expect(loaded.outputs == ["ipa": "/x.ipa"])
        #expect(loaded.queueNote == "waiting")
    }

    @Test func upsertStepKeepsStartOfARepeatedRunningAndStoresDetailAndStages() throws {
        let build = makeBuild()
        try builds.insert(build, workflow: workflow)
        let job = build.jobs[0].id
        let t1 = Date(timeIntervalSince1970: 1_800_000_001)
        let t2 = Date(timeIntervalSince1970: 1_800_000_002)
        let t3 = Date(timeIntervalSince1970: 1_800_000_003)
        let name = "post-action:testflight"
        try builds.upsertStep(jobID: job, StepUpdate(name: name, status: .running, at: t1))
        try builds.upsertStep(jobID: job, StepUpdate(
            name: name, status: .running, at: t2, stages: [StepStage(name: "Uploaded", status: .succeeded)]))
        try builds.upsertStep(jobID: job, StepUpdate(
            name: name, status: .warning, at: t3, detail: "Groups: refused",
            stages: [StepStage(name: "Uploaded", status: .succeeded), StepStage(name: "Groups", status: .failed, detail: "refused")]))
        // A later update without detail or stages keeps them.
        try builds.upsertStep(jobID: job, StepUpdate(name: name, status: .warning, at: t3))
        let step = try #require(try builds.job(id: job)?.steps.first)
        #expect(step.startedAt == t1)
        #expect(step.finishedAt == t3)
        #expect(step.status == .warning)
        #expect(step.detail == "Groups: refused")
        #expect(step.stages?.map(\.status) == [.succeeded, .failed])
        try builds.upsertStep(jobID: job, StepUpdate(name: "archive", status: .cancelled, at: t3))
        #expect(try builds.job(id: job)?.steps.last?.finishedAt == t3)
    }

    @Test func workflowRoundTrips() throws {
        let build = makeBuild()
        try builds.insert(build, workflow: workflow)
        #expect(try builds.workflow(buildID: build.id) == workflow)
        #expect(try builds.workflow(buildID: UUID()) == nil)
    }

    @Test func conditionalTransitionLeavesFinishedJobAlone() throws {
        let build = makeBuild()
        try builds.insert(build, workflow: workflow)
        let job = build.jobs[0].id
        let t1 = Date(timeIntervalSince1970: 1_800_000_001)
        let t2 = Date(timeIntervalSince1970: 1_800_000_002)
        try builds.setJobStatus(id: job, status: .succeeded, at: t1)
        let moved = try builds.transitionJob(
            id: job, from: [.assigned, .running], to: .failed, at: t2, failureReason: "worker lost")
        #expect(!moved)
        let loaded = try #require(try builds.job(id: job))
        #expect(loaded.status == .succeeded)
        #expect(loaded.finishedAt == t1)
        #expect(loaded.failureReason == nil)
        // Unassigning only applies to an assigned job.
        #expect(!(try builds.unassign(jobID: job)))
        #expect(try builds.job(id: job)?.status == .succeeded)
    }

    @Test func machineGuardedTransitionRefusesAJobReassignedToAnotherMachine() throws {
        let build = makeBuild()
        try builds.insert(build, workflow: workflow)
        let job = build.jobs[0].id
        let (machineA, machineB) = (UUID(), UUID())
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(try builds.assign(jobID: job, to: machineA, at: t0))
        // A looked the job up while it was its own; it is requeued and assigned to B before A transitions it.
        #expect(try builds.unassign(jobID: job))
        #expect(try builds.assign(jobID: job, to: machineB, at: t0))
        #expect(!(try builds.transitionJob(id: job, from: [.assigned], to: .running, at: t0, machineID: machineA)))
        #expect(try builds.job(id: job)?.status == .assigned)
        #expect(try builds.transitionJob(id: job, from: [.assigned], to: .running, at: t0, machineID: machineB))
        #expect(try builds.job(id: job)?.status == .running)
    }

    @Test func duplicateReservedNumberThrows() throws {
        try builds.reserveNumber(appID: app.id, number: 5, buildID: UUID())
        #expect(throws: (any Error).self) { try builds.reserveNumber(appID: app.id, number: 5, buildID: UUID()) }
        try builds.reserveNumber(appID: app.id, number: 6, buildID: UUID())
    }

    @Test func counterAndTransactionVariants() throws {
        #expect(try builds.highestAssigned(appID: app.id) == nil)
        let build = makeBuild(number: 7)
        try builds.inTransaction { db in
            try BuildRepository.reserveNumber(db, appID: app.id, number: 7, buildID: build.id)
            try BuildRepository.setHighestAssigned(db, appID: app.id, 7)
            #expect(try BuildRepository.highestAssigned(db, appID: app.id) == 7)
        }
        try builds.setHighestAssigned(appID: app.id, 9)
        #expect(try builds.highestAssigned(appID: app.id) == 9)
    }
}
