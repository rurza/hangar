import Foundation
import HangarCore
import Testing

@testable import HangarWorker

/// The answers of `POST jobs/{id}/developer-id` that share a status but not a meaning.
@Suite struct ServerConnectionDeveloperIDTests {
    private static let identity = JobSigningIdentity(p12: Data("p12".utf8), password: "pw")

    private static func answer(_ status: Int, _ body: Data) throws -> DeveloperIDAnswer {
        try HTTPServerConnection.developerIDAnswer(status: status, body: body, path: "jobs/J/developer-id")
    }

    private static func refusal(_ code: String) throws -> Data {
        try JSONCoding.encoder.encode(APIError(code: code, message: "why"))
    }

    @Test func tellsNoCertificateAndAnOlderServerFromOtherRefusals() throws {
        #expect(try Self.answer(200, try JSONCoding.encoder.encode(Self.identity)) == .identity(Self.identity))
        #expect(try Self.answer(409, try Self.refusal("developer_id_unavailable")) == .unavailable("why"))
        // A route the server does not know, answered by Hangar or by a proxy in front of it.
        #expect(try Self.answer(404, try Self.refusal("not_found")) == .unsupported)
        #expect(try Self.answer(404, Data("<html>".utf8)) == .unsupported)
        // Taking these for an older server would export without the certificate and fail with Xcode's words instead.
        for (status, code) in [(409, "job_state_conflict"), (404, "job_not_found"), (500, "internal_error")] {
            #expect(throws: ServerConnectionError.refused(status, APIError(code: code, message: "why"))) {
                try Self.answer(status, try Self.refusal(code))
            }
        }
        #expect(throws: ServerConnectionError.status(502, method: "POST", path: "jobs/J/developer-id")) {
            try Self.answer(502, Data("<html>".utf8))
        }
    }
}
