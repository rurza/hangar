import Foundation
import HangarClient
import HangarCore
import Testing

@testable import hangar

private typealias H = CLIHarness

@Suite struct SigningCommandTests {
    static let status = SigningStatus(
        state: .active,
        identity: SigningIdentityInfo(
            name: "Apple Development: Created via API (TEAM123456)", teamID: "TEAM123456", serialNumber: "5A1B",
            expiresAt: H.t0.addingTimeInterval(365 * 86_400), createdAt: H.t0, origin: .created, ascCertificateID: "CERT1"),
        canCreate: false, createBlockedReason: "valid")

    @Test func statusShowsTheCertificate() async throws {
        let result = await H(responses: [try H.json(Self.status)]).run(["signing", "status"])
        #expect(result.exitCode == 0)
        #expect(result.out.contains("Apple Development: Created via API (TEAM123456)"))
        #expect(result.out.contains("created by Hangar") && result.out.contains("CERT1"))
        #expect(result.requests.first?.url?.path == "/api/v1/signing")
    }

    @Test func createNeedsYesAndThenPostsOnce() async throws {
        let refused = await H().run(["signing", "create"])
        #expect(refused.exitCode == 1)
        #expect(refused.requests.isEmpty)
        #expect(refused.err.contains("one Apple Development certificate"))

        let harness = H(responses: [try H.json(SigningCreateResponse(status: Self.status), status: 201)])
        let result = await harness.run(["signing", "create", "--yes"])
        #expect(result.exitCode == 0)
        #expect(result.requests.map(\.httpMethod) == ["POST"])
        #expect(result.requests.first?.url?.path == "/api/v1/signing/certificate")
    }

    @Test func importSendsTheP12AndThePasswordFromTheEnvironment() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("id-\(UUID().uuidString).p12")
        try Data("p12-bytes".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let harness = H(responses: [try H.json(Self.status, status: 201)], environment: ["HANGAR_P12_PASSWORD": "pw"])
        let result = await harness.run(["signing", "import", file.path])
        #expect(result.exitCode == 0)
        #expect(try result.bodies(ImportSigningIdentityRequest.self) == [ImportSigningIdentityRequest(p12: Data("p12-bytes".utf8), password: "pw")])
        #expect(!result.out.contains("pw\n"))
    }

    @Test func removeNeedsYesAndSaysNothingIsRevoked() async throws {
        #expect(await H().run(["signing", "remove"]).requests.isEmpty)
        let none = SigningStatus(state: .none, identity: nil, canCreate: true)
        let result = await H(responses: [try H.json(none)]).run(["signing", "remove", "--yes"])
        #expect(result.exitCode == 0)
        #expect(result.requests.first?.httpMethod == "DELETE")
        #expect(result.out.contains("not revoked"))
    }

    static let identities = [
        KeychainIdentity(sha1: "38BF7BAD545F1A19D7F94D220A2BEF4869C6E747", name: "Apple Development: Jane Doe (RF5D7S3VFD)",
                         teamID: "YL78V8PY6H", expiresAt: H.t0.addingTimeInterval(200 * 86_400)),
        KeychainIdentity(sha1: "9C1E00AA11BB22CC33DD44EE55FF667788990011", name: "Apple Development: Jane Doe (3XJK9Q34L2)",
                         teamID: "UW59D26V9C", expiresAt: H.t0.addingTimeInterval(60 * 86_400)),
    ]

    /// One identity is taken as it is; among several, --identity picks by SHA-1 start, team or name, and anything
    /// else lists them all.
    @Test func keychainChoosesOneIdentityOrListsThem() throws {
        let utc = TimeZone(identifier: "UTC")!
        let only = try IdentitySource.choose(nil, from: [Self.identities[0]], kind: .development, timeZone: utc)
        #expect(only.teamID == "YL78V8PY6H")
        #expect(try IdentitySource.choose("38bf7b", from: Self.identities, kind: .development, timeZone: utc).teamID == "YL78V8PY6H")
        #expect(try IdentitySource.choose("UW59D26V9C", from: Self.identities, kind: .development, timeZone: utc).teamID == "UW59D26V9C")
        #expect(try IdentitySource.choose("3XJK", from: Self.identities, kind: .development, timeZone: utc).teamID == "UW59D26V9C")
        #expect(throws: CLIError.self) { try IdentitySource.choose(nil, from: Self.identities, kind: .development, timeZone: utc) }
        #expect(throws: CLIError.self) { try IdentitySource.choose("nothing", from: Self.identities, kind: .development, timeZone: utc) }
        #expect(throws: CLIError.self) { try IdentitySource.choose(nil, from: [], kind: .development, timeZone: utc) }
    }

    @Test func keychainAndAFileAreExclusive() async throws {
        let both = await H(responses: []).run(["signing", "import", "id.p12", "--keychain"])
        #expect(both.exitCode != 0)
        #expect(both.requests.isEmpty)
        let neither = await H(responses: []).run(["signing", "import"])
        #expect(neither.exitCode != 0)
    }

    static let developerID = SigningStatus(
        state: .expired,
        identity: SigningIdentityInfo(
            name: "Developer ID Application: Acme Ltd (TEAM123456)", teamID: "TEAM123456", serialNumber: "7C",
            expiresAt: H.t0, createdAt: H.t0, origin: .imported),
        canCreate: false)

    /// Each command goes to the Developer ID certificate and never to the one for VM builds, whose copy `remove` would
    /// delete, and what it says never offers to create or renew one.
    @Test func developerIDCommandsLeaveTheVMBuildsCertificateAlone() async throws {
        let shown = await H(responses: [try H.json(Self.developerID)]).run(["signing", "developer-id"])
        #expect(shown.exitCode == 0)
        #expect(shown.requests.map(\.path) == ["GET /api/v1/signing/developer-id"])
        #expect(shown.out.contains("Acme Ltd") && shown.out.contains("Remove this one and import a new one"))
        #expect(!shown.out.contains("signing create"))

        let file = FileManager.default.temporaryDirectory.appendingPathComponent("id-\(UUID().uuidString).p12")
        try Data("p12-bytes".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let imported = await H(responses: [try H.json(Self.developerID, status: 201)], environment: ["HANGAR_P12_PASSWORD": "pw"])
            .run(["signing", "developer-id", "import", file.path])
        #expect(imported.requests.map(\.path) == ["POST /api/v1/signing/developer-id/import"])
        #expect(try imported.bodies(ImportSigningIdentityRequest.self) == [ImportSigningIdentityRequest(p12: Data("p12-bytes".utf8), password: "pw")])

        let refused = await H().run(["signing", "developer-id", "remove"])
        #expect(refused.exitCode == 1 && refused.requests.isEmpty)
        #expect(refused.err.contains("only on Macs with their own"))
        let none = SigningStatus(state: .none, identity: nil, canCreate: false)
        let removed = await H(responses: [try H.json(none)]).run(["signing", "developer-id", "remove", "--yes"])
        #expect(removed.requests.map(\.path) == ["DELETE /api/v1/signing/developer-id"])
    }

    /// On a terminal the password is asked for by name and ends at Return; stdin is not read to its end.
    @Test func importAsksForThePasswordOnATerminal() async throws {
        var harness = H(responses: [try H.json(Self.status)])
        harness.terminalLine = "typed"
        harness.stdin = "never read"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("hangar-dev.p12")
        try Data([1, 2, 3]).write(to: file)
        let result = await harness.run(["signing", "import", file.path])
        #expect(result.exitCode == 0)
        #expect(result.err.contains("Password for hangar-dev.p12: "))
        #expect(try result.bodies(ImportSigningIdentityRequest.self).map(\.password) == ["typed"])
    }
}

extension URLRequest {
    /// "GET /api/v1/signing"
    fileprivate var path: String { "\(httpMethod ?? "GET") \(url?.path ?? "")" }
}
