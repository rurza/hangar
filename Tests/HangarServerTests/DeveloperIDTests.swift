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
