import Foundation
import HangarCore
import Hummingbird
import HummingbirdTesting
import Security
import Testing

@testable import HangarServer

/// Apple's part in a Developer ID certificate: a root, and the intermediate that issues them. Everything is made here
/// with openssl; no keychain and no network.
struct FakeDeveloperIDCA {
    static let name = "Developer ID Application: Acme Ltd (TEAM123456)"

    let directory: String
    let root: Data
    let intermediate: Data

    init() async throws {
        directory = try scratch()
        try Data("basicConstraints=critical,CA:TRUE\n".utf8).write(to: URL(fileURLWithPath: directory + "/ca.ext"))
        for key in ["root", "intermediate", "leaf"] {
            _ = try await openssl(["genrsa", "-out", "\(directory)/\(key).key", "2048"])
        }
        _ = try await openssl([
            "req", "-x509", "-new", "-key", directory + "/root.key", "-subj", "/CN=Fake Root", "-days", "3000",
            "-out", directory + "/root.pem",
        ])
        try await Self.issue(
            in: directory, "intermediate", subject: "/CN=Fake Developer ID CA", by: "root", days: 2000,
            extra: ["-extfile", directory + "/ca.ext"])
        root = try await Self.der(directory + "/root.pem")
        intermediate = try await Self.der(directory + "/intermediate.pem")
    }

    /// A certificate for the same key each time, and its `.p12` as Keychain Access exports it: with the certificate
    /// that issued it only when the owner selected that too.
    func p12(
        commonName: String = name, team: String? = "TEAM123456", days: Int = 300, withIssuer: Bool = true, password: String
    ) async throws -> Data {
        try await Self.issue(
            in: directory, "leaf", subject: "/CN=\(commonName)" + (team.map { "/OU=\($0)" } ?? "") + "/O=Acme Ltd/C=US",
            by: "intermediate", days: days)
        _ = try await openssl(
            ["pkcs12", "-export", "-inkey", directory + "/leaf.key", "-in", directory + "/leaf.pem"]
                + (withIssuer ? ["-certfile", directory + "/intermediate.pem"] : [])
                + ["-passout", "stdin", "-out", directory + "/id.p12"],
            input: password)
        return try Data(contentsOf: URL(fileURLWithPath: directory + "/id.p12"))
    }

    /// The certificate of the last `p12`.
    func leaf() async throws -> Data { try await Self.der(directory + "/leaf.pem") }

    private static func issue(
        in directory: String, _ name: String, subject: String, by issuer: String, days: Int, extra: [String] = []
    ) async throws {
        _ = try await openssl([
            "req", "-new", "-key", "\(directory)/\(name).key", "-subj", subject, "-out", "\(directory)/\(name).csr",
        ])
        _ = try await openssl([
            "x509", "-req", "-in", "\(directory)/\(name).csr", "-CA", "\(directory)/\(issuer).pem",
            "-CAkey", "\(directory)/\(issuer).key", "-set_serial", "7", "-days", "\(days)", "-out", "\(directory)/\(name).pem",
        ] + extra)
    }

    private static func der(_ pem: String) async throws -> Data {
        _ = try await openssl(["x509", "-in", pem, "-outform", "DER", "-out", pem + ".der"])
        return try Data(contentsOf: URL(fileURLWithPath: pem + ".der"))
    }
}

/// The owner's Developer ID certificate on the server: imported and removed, apart from the one for VM builds.
@Suite(.timeLimit(.minutes(2))) struct DeveloperIDTests {
    typealias Setup = SigningTests.Setup

    private static func importP12(
        _ client: some TestClientProtocol, _ p12: Data, password: String, to path: String = "signing/developer-id/import"
    ) async throws -> (HTTPResponse.Status, Data) {
        try await client.execute(
            uri: "/api/v1/\(path)", method: .post, headers: jsonHeaders,
            body: try body(ImportSigningIdentityRequest(p12: p12, password: password))
        ) { response in (response.status, Data(response.body.readableBytesView)) }
    }

    private static func status(_ client: some TestClientProtocol, _ path: String = "signing/developer-id") async throws -> SigningStatus {
        try await client.execute(uri: "/api/v1/\(path)", method: .get) { try decode(SigningStatus.self, $0) }
    }

    /// Another Mac may lack Apple's intermediate, so what is stored carries it (and not the root). The two identities
    /// never touch each other.
    @Test func importsTheCertificateTogetherWithItsIssuerNextToTheOneForVMBuilds() async throws {
        let setup = try await Setup()
        let server = setup.fixture.server
        let ca = try await FakeDeveloperIDCA()
        let p12 = try await ca.p12(password: "owner's password")
        let leaf = try await ca.leaf()
        try await setup.fixture.test { client throws in
            let (status, data) = try await Self.importP12(client, p12, password: "owner's password")
            #expect(status == .created)
            let imported = try JSONCoding.decoder.decode(SigningStatus.self, from: data)
            #expect(imported.state == .active)
            #expect(imported.identity?.name == FakeDeveloperIDCA.name)
            #expect(imported.identity?.teamID == "TEAM123456")
            #expect(imported.identity?.origin == .imported)
            #expect(!imported.canCreate && imported.createBlockedReason != nil)

            let stored = try #require(try server.developerID.jobIdentity())
            #expect(stored.password != "owner's password")
            #expect(!String(decoding: data, as: UTF8.self).contains(stored.password))
            let file = try scratch() + "/check.p12"
            try stored.p12.write(to: URL(fileURLWithPath: file))
            let certificates = try await openssl(["pkcs12", "-in", file, "-nokeys", "-passin", "stdin"], input: stored.password)
            #expect(Set(SigningCrypto.pemBlocks(certificates, label: "CERTIFICATE")) == [leaf, ca.intermediate])

            #expect(try await Self.importP12(client, p12, password: "owner's password").0 == .conflict)

            #expect(try await Self.status(client, "signing").state == .none)
            #expect(try await setup.create(client).0 == .created)
            try await client.execute(uri: "/api/v1/signing/developer-id", method: .delete) { #expect($0.status == .ok) }
            #expect(try await Self.status(client).state == .none)
            #expect(try await Self.status(client, "signing").state == .active)
        }
        #expect(setup.asc.revoked.isEmpty)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: setup.fixture.directory.path).filter { $0.hasPrefix(".signing-") }
        #expect(leftovers.isEmpty)
    }

    struct Refusal: Sendable, CustomTestStringConvertible {
        var commonName = FakeDeveloperIDCA.name
        var team: String? = "TEAM123456"
        var withIssuer = true
        var laterByDays = 0
        var path = "signing/developer-id/import"
        var says: String
        var testDescription: String { says }
    }

    @Test(arguments: [
        Refusal(path: "signing/import", says: "Import it as the Developer ID certificate in Settings › Signing."),
        Refusal(
            commonName: "Apple Development: Jane Doe (ABCDE12345)",
            says: "Import it as the certificate for VM builds in Settings › Signing."),
        Refusal(
            commonName: "Developer ID Installer: Acme Ltd (TEAM123456)", says: "is not a Developer ID Application certificate."),
        Refusal(team: nil, says: "does not name its team"),
        Refusal(laterByDays: 301, says: "This certificate expired on"),
        Refusal(withIssuer: false, says: "could not find the Apple certificate that issued this one"),
    ])
    func refusesWhatNoMacCouldSignWith(_ refusal: Refusal) async throws {
        let setup = try await Setup()
        let p12 = try await FakeDeveloperIDCA().p12(
            commonName: refusal.commonName, team: refusal.team, withIssuer: refusal.withIssuer, password: "x")
        setup.now.advance(by: TimeInterval(refusal.laterByDays) * 86_400)
        try await setup.fixture.test { client throws in
            let (status, data) = try await Self.importP12(client, p12, password: "x", to: refusal.path)
            #expect(status == .badRequest)
            let error = try JSONCoding.decoder.decode(APIError.self, from: data)
            #expect(error.code == "invalid_identity")
            #expect(error.message.contains(refusal.says), "\(error.message)")
            #expect(try await Self.status(client).state == .none)
            #expect(try await Self.status(client, "signing").state == .none)
        }
    }

    private static func keychainImport(
        _ client: some TestClientProtocol, _ request: ImportKeychainIdentityRequest
    ) async throws -> (HTTPResponse.Status, Data) {
        try await client.execute(
            uri: "/api/v1/signing/keychain/import", method: .post, headers: jsonHeaders, body: try body(request)
        ) { response in (response.status, Data(response.body.readableBytesView)) }
    }

    private static func identity(_ sha1: String, _ name: String = FakeDeveloperIDCA.name) -> KeychainIdentity {
        KeychainIdentity(sha1: sha1, name: name, teamID: "TEAM123456", expiresAt: Date().addingTimeInterval(86_400 * 300))
    }

    @Test func importsFromTheServerMacsKeychain() async throws {
        let keychain = FakeKeychain()
        keychain.add(Self.identity("DE11", "Apple Development: Jane Doe (ABCDE12345)"), p12: Data(), password: "")
        keychain.add(Self.identity("D1D1"), p12: try await FakeDeveloperIDCA().p12(password: "k"), password: "k")
        let setup = try await Setup(keychain: keychain)
        try await setup.fixture.test { client throws in
            func listed(_ query: String) async throws -> [String] {
                try await client.execute(uri: "/api/v1/signing/keychain\(query)", method: .get) {
                    try decode([KeychainIdentity].self, $0).map(\.sha1)
                }
            }
            #expect(try await listed("") == ["DE11"])
            #expect(try await listed("?kind=developer-id") == ["D1D1"])
            try await client.execute(uri: "/api/v1/signing/keychain?kind=installer", method: .get) { #expect($0.status == .badRequest) }

            #expect(try await Self.keychainImport(client, ImportKeychainIdentityRequest(sha1: "D1D1", kind: .developerID)).0 == .created)
            #expect(try await Self.status(client).identity?.name == FakeDeveloperIDCA.name)
            #expect(try await Self.status(client, "signing").state == .none)
        }
    }

    /// The worker's answer names only the request, so the request has to remember which certificate it was for.
    @Test func anotherMacsAnswerBecomesTheCertificateThatWasAskedFor() async throws {
        let setup = try await Setup(local: false)
        let server = setup.fixture.server
        let (laptop, token) = try server.createMachine(name: "laptop", maxConcurrentJobs: 1)
        let p12 = try await FakeDeveloperIDCA().p12(password: "one-time")
        var report = WorkerAPITests.report()
        report.developmentIdentities = [Self.identity("DE11", "Apple Development: Jane Doe (ABCDE12345)")]
        report.developerIDIdentities = [Self.identity("D1D1")]
        let auth: HTTPFields = [.authorization: "Bearer \(token)", .contentType: "application/json"]
        try await setup.fixture.test { [report] client throws in
            func heartbeat() async throws -> KeychainExportRequest? {
                try await client.execute(
                    uri: "/api/v1/worker/heartbeat", method: .post, headers: auth, body: try body(HeartbeatRequest(report: report))
                ) { try decode(HeartbeatResponse.self, $0).keychainExport }
            }
            func ask(_ sha1: String, _ kind: SigningIdentityKind?) async throws -> (HTTPResponse.Status, Data) {
                try await Self.keychainImport(client, ImportKeychainIdentityRequest(sha1: sha1, machineID: laptop.id, kind: kind))
            }
            _ = try await heartbeat()
            // In that Mac's keychain, but not as a Developer ID certificate.
            #expect(try await ask("DE11", .developerID).0 == .notFound)
            let (status, data) = try await ask("D1D1", .developerID)
            #expect(status == .accepted)
            let started = try JSONCoding.decoder.decode(KeychainImport.self, from: data)
            // Its worker exports one at a time: the other certificate has to wait, not to follow this one.
            #expect(try await ask("DE11", nil).0 == .conflict)

            #expect(try await heartbeat() == KeychainExportRequest(id: started.id, sha1: "D1D1"))
            try await client.execute(
                uri: "/api/v1/worker/keychain-exports/\(started.id.uuidString)", method: .post, headers: auth,
                body: try body(KeychainExportUpload(p12: p12, password: "one-time"))
            ) { #expect($0.status == .noContent) }
            #expect(try await Self.status(client).identity?.name == FakeDeveloperIDCA.name)
            #expect(try await Self.status(client, "signing").state == .none)
        }
    }

    /// The chain macOS builds runs from the certificate to the root; every Mac has the root already.
    @Test func onlyTheCertificatesBetweenTheLeafAndTheRootTravel() async throws {
        let ca = try await FakeDeveloperIDCA()
        _ = try await ca.p12(password: "x")
        let chain = try [try await ca.leaf(), ca.intermediate, ca.root].map {
            try #require(SecCertificateCreateWithData(nil, $0 as CFData))
        }
        #expect(CertificateChain.intermediates(in: chain) == [ca.intermediate])
        #expect(CertificateChain.intermediates(in: [chain[0]]).isEmpty)
    }
}

/// Lending the certificate to a Mac for its export: who gets it, and when.
@Suite(.timeLimit(.minutes(1))) struct DeveloperIDExportTests {
    typealias Setup = WorkerAPITests.Setup
    static let t0 = WorkerAPITests.t0
    static let identity = JobSigningIdentity(p12: Data("fake-p12".utf8), password: "p12-password")
    static let workflowFile = """
        version: 1
        workflows:
          release:
            project: Legilo.xcodeproj
            xcode: "27.2"
            team: TEAM123456
            actions:
              - { scheme: Legilo, platform: macos, export: developer-id }
              - { scheme: LegiloMobile, platform: ios, export: app-store-connect }
        """

    static func store(_ server: HangarServerApp, team: String = "TEAM123456", expiresAt: Date = t0.addingTimeInterval(86_400)) throws {
        try server.developerID.repository.save(
            identity,
            info: SigningIdentityInfo(
                name: "Developer ID Application: Acme Ltd (\(team))", teamID: team, serialNumber: "01", expiresAt: expiresAt,
                createdAt: t0, origin: .imported))
    }

    private static func ask(
        _ client: some TestClientProtocol, _ job: Job, token: String, archiveTeam: String? = nil
    ) async throws -> (status: HTTPResponse.Status, data: Data) {
        try await client.execute(
            uri: "/api/v1/worker/jobs/\(job.id.uuidString)/developer-id", method: .post, headers: WorkerAPITests.auth(token),
            body: try archiveTeam.map { try body(JobDeveloperIDRequest(teamID: $0)) }
        ) { ($0.status, Data($0.body.readableBytesView)) }
    }

    private static func code(_ answer: (status: HTTPResponse.Status, data: Data)) -> String? {
        try? JSONCoding.decoder.decode(APIError.self, from: answer.data).code
    }

    private static func exporting(_ server: HangarServerApp, _ job: Job, _ status: StepStatus = .running) throws {
        try server.builds.setJobStatus(id: job.id, status: .running, at: t0)
        try server.builds.upsertStep(jobID: job.id, StepUpdate(name: StepName.export, status: status, at: t0))
    }

    @Test func onlyTheMacOfTheJobGetsItAndOnlyWhileItExports() async throws {
        let setup = try await Setup(workflow: "release", workflowFile: Self.workflowFile)
        let server = setup.fixture.server
        try Self.store(server)
        let developerID = try #require(setup.build.jobs.first { $0.action.export == .developerID })
        let appStore = try #require(setup.build.jobs.first { $0.action.export == .appStoreConnect })
        let (_, otherToken) = try server.machines.create(name: "other")
        try await setup.fixture.test { client throws in
            #expect(Self.code(try await Self.ask(client, developerID, token: setup.token)) == "job_state_conflict", "not started")
            // The repository's own scripts and its build run before the export.
            try server.builds.setJobStatus(id: developerID.id, status: .running, at: Self.t0)
            try server.builds.upsertStep(jobID: developerID.id, StepUpdate(name: StepName.archive, status: .running, at: Self.t0))
            #expect(Self.code(try await Self.ask(client, developerID, token: setup.token)) == "job_state_conflict", "archiving")

            try Self.exporting(server, developerID)
            let answer = try await Self.ask(client, developerID, token: setup.token)
            #expect(answer.status == .ok)
            #expect(try JSONCoding.decoder.decode(JobSigningIdentity.self, from: answer.data) == Self.identity)
            #expect(Self.code(try await Self.ask(client, developerID, token: otherToken)) == "job_not_assigned_to_machine")

            try Self.exporting(server, developerID, .succeeded)
            #expect(Self.code(try await Self.ask(client, developerID, token: setup.token)) == "job_state_conflict", "exported")

            try Self.exporting(server, appStore)
            #expect(Self.code(try await Self.ask(client, appStore, token: setup.token)) == "not_a_developer_id_archive")
        }
    }

    /// The worker shows this message as the reason the build failed, so it says what to do.
    @Test func withoutAUsableCertificateItSaysWhy() async throws {
        let setup = try await Setup(workflow: "release", workflowFile: Self.workflowFile)
        let server = setup.fixture.server
        let job = try #require(setup.build.jobs.first { $0.action.export == .developerID })
        try Self.exporting(server, job)
        try await setup.fixture.test { client throws in
            func refusal() async throws -> String {
                let answer = try await Self.ask(client, job, token: setup.token)
                #expect(answer.status == .conflict)
                let error = try JSONCoding.decoder.decode(APIError.self, from: answer.data)
                #expect(error.code == "developer_id_unavailable")
                return error.message
            }
            #expect(try await refusal() == "no Developer ID certificate for team TEAM123456: import one in Settings › Signing")
            try Self.store(server, team: "OTHER12345")
            #expect(try await refusal() == "no Developer ID certificate for team TEAM123456: the one in Settings › Signing is for team OTHER12345")
            // t0 is 15 Jan 2027, 08:00 UTC: expired to the second.
            try Self.store(server, expiresAt: Self.t0)
            #expect(try await refusal() == "Hangar's Developer ID certificate expired on 15 Jan 2027: import a new one in Settings › Signing")
        }
    }

    /// The team that signed the archive counts when the workflow names none: with another team's certificate the
    /// export fails with Xcode's words. A worker that could not read it sends nothing.
    @Test func withoutATeamInTheWorkflowTheArchivesCounts() async throws {
        let setup = try await Setup(
            workflow: "release", workflowFile: Self.workflowFile.replacingOccurrences(of: "    team: TEAM123456\n", with: ""))
        let server = setup.fixture.server
        let job = try #require(setup.build.jobs.first { $0.action.export == .developerID })
        try Self.exporting(server, job)
        try Self.store(server)
        try await setup.fixture.test { client throws in
            let refused = try await Self.ask(client, job, token: setup.token, archiveTeam: "OTHER12345")
            #expect(try JSONCoding.decoder.decode(APIError.self, from: refused.data) == APIError(
                code: "developer_id_unavailable",
                message: "no Developer ID certificate for team OTHER12345: the one in Settings › Signing is for team TEAM123456"))
            #expect(try await Self.ask(client, job, token: setup.token, archiveTeam: "TEAM123456").status == .ok)
            #expect(try await Self.ask(client, job, token: setup.token).status == .ok)
        }
    }
}

/// A Developer ID archive is not given to a Mac that could not export it.
@Suite(.timeLimit(.minutes(1))) struct DeveloperIDSchedulingTests {
    static let problem = "no Developer ID certificate: import one in Settings › Signing"

    struct Case: Sendable {
        /// The teams of the Mac's own Developer ID certificates; nil: its worker does not say.
        var own: [String]?
        var team: String? = "TEAM123456"
        var export = ExportMethod.developerID
        var teamKey = true
        /// Whether the server has a certificate that can sign it.
        var server = false
        var canTakeIt: Bool
    }

    @Test(arguments: [
        Case(own: [], canTakeIt: false),
        Case(own: ["OTHER12345"], canTakeIt: false),
        Case(own: ["OTHER12345", "TEAM123456"], canTakeIt: true),
        Case(own: ["OTHER12345"], team: nil, canTakeIt: true),
        Case(own: [], server: true, canTakeIt: true),
        // An older worker may well have one: it gets the build as it did before.
        Case(own: nil, canTakeIt: true),
        // An individual key leaves signing to the Mac's Xcode account.
        Case(own: [], teamKey: false, canTakeIt: true),
        Case(own: [], export: .appStoreConnect, canTakeIt: true),
    ], [false, true])
    func eligibility(_ wanted: Case, vm: Bool) {
        // A VM Mac refuses an individual key for another reason.
        if vm, !wanted.teamKey { return }
        let action = WorkflowAction(scheme: "Legilo", platform: .macOS, export: wanted.export)
        let job = SchedulerLoop.queuedJob(
            id: UUID(), buildID: UUID(), createdAt: Date(), action: action,
            workflow: Workflow(xcode: "27.2", teamID: wanted.team, actions: [action]), pinned: nil, teamKey: wanted.teamKey,
            developerIDProblem: { _ in wanted.server ? nil : Self.problem })
        var report = WorkerAPITests.report()
        report.developerIDIdentities = wanted.own?.map {
            KeychainIdentity(sha1: $0, name: "Developer ID Application: Acme (\($0))", teamID: $0, expiresAt: .distantFuture)
        }
        if vm {
            report.vm = VMReport(
                slots: 1, configuredSlots: 1, freeSlots: 1, storageFreeGB: 200, networkFilter: true,
                images: [VMImageInfo(name: "xcode-27.2", macOS: "26.6.2", xcode: "27.2")])
        }
        let mac = SchedulerLoop.snapshot(
            Machine(id: UUID(), name: "mini", lastSeenAt: Date(), report: report, createdAt: Date(), vmBuilds: vm),
            runningJobs: 0, now: Date())
        #expect(Scheduler.ineligibility(of: job, on: mac, minFreeDiskGB: 20) == (wanted.canTakeIt ? [] : [.noDeveloperID(Self.problem)]))
    }

    /// The deploy check blocks (nothing is compiled, no build number spent), and a build queued anyway waits with the
    /// reason, until the server has a certificate of the workflow's team.
    @Test func theDeployCheckAndTheQueueAskTheServersCertificateForTheWorkflowsTeam() async throws {
        let now = ManualNow(WorkerAPITests.t0)
        let fixture = try APIFixture(now: { now() })
        let server = fixture.server
        try fixture.createApp()
        try fixture.storeASCKey(keyID: "KEY", issuerID: "issuer", privateKey: "PEM")
        fixture.host.state.withLock {
            $0.files[WorkflowFile.path] = """
                version: 1
                workflows:
                  release:
                    project: Legilo.xcodeproj
                    xcode: "27.2"
                    team: TEAM123456
                    actions:
                      - { scheme: Legilo, platform: macos, export: developer-id }
                """
        }
        var report = WorkerAPITests.report()
        report.developerIDIdentities = []
        let mini = try server.machines.create(name: "mini").0
        try server.machines.updateReport(id: mini.id, report: report, seenAt: now())
        let build = try await server.buildService.deploy(DeployRequest(app: "legilo", workflow: "release", ref: "main"))
        let jobID = try #require(build.jobs.first?.id)
        try await fixture.test { client throws in
            func check() async throws -> DeployCheck {
                try await client.execute(uri: "/api/v1/apps/legilo/deploy-check?workflow=release&ref=main", method: .get) {
                    try decode(DeployCheck.self, $0)
                }
            }
            let missing = "no Developer ID certificate for team TEAM123456: import one in Settings › Signing"
            #expect(try await check().blocking.map(\.reasons) == [["mini": [missing]]])
            try await server.scheduler.tick()
            #expect(try server.builds.job(id: jobID)?.queueNote == "mini: \(missing)")

            try DeveloperIDExportTests.store(server, team: "OTHER12345")
            #expect(try await !check().canDeploy)

            try DeveloperIDExportTests.store(server)
            #expect(try await check().canDeploy)
            try await server.scheduler.tick()
            #expect(try server.builds.job(id: jobID)?.machineID == mini.id)
        }
    }
}
