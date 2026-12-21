import Foundation
import HangarCore

/// The worker's side of the server's `/api/v1/worker` routes.
public protocol ServerConnection: Sendable {
    func heartbeat(_ request: HeartbeatRequest) async throws -> HeartbeatResponse
    /// Long-polls for up to `wait` seconds; nil when nothing was assigned in that time.
    func nextJob(wait: Int) async throws -> JobAssignment?
    func start(jobID: UUID) async throws
    func step(jobID: UUID, _ update: StepUpdate) async throws
    /// The worker build and the Xcode the job runs with (`POST jobs/{id}/info`).
    func info(jobID: UUID, _ info: JobRunInfo) async throws
    func log(jobID: UUID, _ batch: LogBatch) async throws
    func uploadArtifact(jobID: UUID, name: String, fileURL: URL) async throws
    func finish(jobID: UUID, _ result: JobResult) async throws
    /// Asks for the owner's Developer ID certificate, for the export this Mac is running (`POST
    /// jobs/{id}/developer-id`), which signs for `teamID` (nil: not known). Refused to a VM's job token.
    func developerID(jobID: UUID, teamID: String?) async throws -> DeveloperIDAnswer
    /// Answers a `keychainExport` the server handed out (`POST keychain-exports/{id}`).
    func keychainExport(id: UUID, _ upload: KeychainExportUpload) async throws
}

extension ServerConnection {
    /// A connection that cannot answer one (a test double) drops it; the server fails the request after its timeout.
    public func keychainExport(id: UUID, _ upload: KeychainExportUpload) async throws {}
}

/// What the server says to a Mac that asks for the Developer ID certificate.
public enum DeveloperIDAnswer: Equatable, Sendable {
    case identity(JobSigningIdentity)
    /// It has none that can sign this app: why, in its own words, for the build's log.
    case unavailable(String)
    /// It is older than the question.
    case unsupported
}

/// One-job tokens (`POST`/`DELETE jobs/{id}/token`), which a job's VM uses instead of the machine token. Only the
/// machine token may issue or revoke them.
public protocol JobTokenIssuing: Sendable {
    func issueJobToken(jobID: UUID) async throws -> String
    func revokeJobToken(jobID: UUID) async throws
    /// What a VM archive's guest signs with: development profiles, or the optional development key when one is
    /// missing (`POST jobs/{id}/provisioning`, machine token only).
    func provisioning(jobID: UUID, _ request: JobProvisioningRequest) async throws -> JobProvisioning
}

public enum ServerConnectionError: Error, Equatable, CustomStringConvertible {
    /// The response body is not kept: the server's errors may echo what the worker sent.
    case status(Int, method: String, path: String)
    /// The server's own words, for a request that held nothing secret (`developerID`).
    case refused(Int, APIError)
    case notHTTP(path: String)

    public var description: String {
        switch self {
        case .status(let status, let method, let path): "\(method) \(path) answered HTTP \(status)"
        case .refused(let status, let error): "the server answered HTTP \(status): \(error.message)"
        case .notHTTP(let path): "\(path) did not answer with an HTTP response"
        }
    }

    /// The server could not be reached, or failed (5xx): worth trying again shortly.
    public static func isTransient(_ error: any Error) -> Bool {
        switch error as? ServerConnectionError {
        case .status(let status, _, _), .refused(let status, _): status >= 500
        case .notHTTP: false
        case nil: (error as NSError).domain == NSURLErrorDomain
        }
    }

    /// A few words for a log line or a failure reason: "Could not connect to the server.", not the URL error's dump.
    public static func brief(_ error: any Error) -> String {
        let bridged = error as NSError
        guard bridged.domain == NSURLErrorDomain else { return "\(error)" }
        return bridged.userInfo[NSLocalizedDescriptionKey] as? String
            ?? "the server could not be reached (URL error \(bridged.code))"
    }
}

/// `ServerConnection` over HTTP with the machine's bearer token on every request.
public struct HTTPServerConnection: ServerConnection, JobTokenIssuing {
    private let baseURL: URL
    private let token: String
    private let session: URLSession

    /// `baseURL` is the server's root, such as `http://mac-mini:8787`.
    public init(baseURL: URL, token: String, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.token = token
        self.session = session
    }

    public func heartbeat(_ request: HeartbeatRequest) async throws -> HeartbeatResponse {
        let (data, _) = try await send("POST", "heartbeat", body: request)
        return try JSONCoding.decoder.decode(HeartbeatResponse.self, from: data)
    }

    public func keychainExport(id: UUID, _ upload: KeychainExportUpload) async throws {
        _ = try await send("POST", "keychain-exports/\(id.uuidString)", body: upload)
    }

    public func nextJob(wait: Int) async throws -> JobAssignment? {
        // The server holds the request for up to `wait` seconds; the timeout must outlast that.
        let (data, status) = try await send(
            "GET", "jobs/next", query: [URLQueryItem(name: "wait", value: String(wait))],
            timeout: TimeInterval(wait + 30))
        guard status != 204 else { return nil }
        return try JSONCoding.decoder.decode(JobAssignment.self, from: data)
    }

    public func start(jobID: UUID) async throws {
        _ = try await send("POST", "jobs/\(jobID.uuidString)/start")
    }

    public func step(jobID: UUID, _ update: StepUpdate) async throws {
        _ = try await send("POST", "jobs/\(jobID.uuidString)/steps", body: update)
    }

    public func info(jobID: UUID, _ info: JobRunInfo) async throws {
        _ = try await send("POST", "jobs/\(jobID.uuidString)/info", body: info)
    }

    public func log(jobID: UUID, _ batch: LogBatch) async throws {
        _ = try await send("POST", "jobs/\(jobID.uuidString)/log", body: batch)
    }

    /// Streams the file from disk, so large archives are never held in memory.
    public func uploadArtifact(jobID: UUID, name: String, fileURL: URL) async throws {
        let path = "jobs/\(jobID.uuidString)/artifacts/\(APIPath.segment(name))"
        var request = request("POST", path)
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let (_, response) = try await Self.retryingLostConnection { try await session.upload(for: request, fromFile: fileURL) }
        _ = try Self.check(response, method: "POST", path: path)
    }

    public func finish(jobID: UUID, _ result: JobResult) async throws {
        _ = try await send("POST", "jobs/\(jobID.uuidString)/finish", body: result)
    }

    public func developerID(jobID: UUID, teamID: String?) async throws -> DeveloperIDAnswer {
        let path = "jobs/\(jobID.uuidString)/developer-id"
        var request = request("POST", path)
        request.httpBody = try JSONCoding.encoder.encode(JobDeveloperIDRequest(teamID: teamID))
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await Self.retryingLostConnection { try await session.data(for: request) }
        guard let http = response as? HTTPURLResponse else { throw ServerConnectionError.notHTTP(path: path) }
        return try Self.developerIDAnswer(status: http.statusCode, body: data, path: path)
    }

    /// Several refusals share a status, so the error's code tells them apart: a 409 is also a job that is not
    /// exporting, and a 404 a job the server no longer has.
    static func developerIDAnswer(status: Int, body: Data, path: String) throws -> DeveloperIDAnswer {
        let refusal = try? JSONCoding.decoder.decode(APIError.self, from: body)
        switch (status, refusal?.code) {
        case (200..<300, _): return .identity(try JSONCoding.decoder.decode(JobSigningIdentity.self, from: body))
        case (409, "developer_id_unavailable"): return .unavailable(refusal?.message ?? "no Developer ID certificate")
        // No such route.
        case (404, "not_found"), (404, nil): return .unsupported
        default:
            throw refusal.map { ServerConnectionError.refused(status, $0) } ?? .status(status, method: "POST", path: path)
        }
    }

    public func issueJobToken(jobID: UUID) async throws -> String {
        let (data, _) = try await send("POST", "jobs/\(jobID.uuidString)/token")
        return try JSONCoding.decoder.decode(JobTokenResponse.self, from: data).token
    }

    public func revokeJobToken(jobID: UUID) async throws {
        _ = try await send("DELETE", "jobs/\(jobID.uuidString)/token")
    }

    public func provisioning(jobID: UUID, _ request: JobProvisioningRequest) async throws -> JobProvisioning {
        // Creating up to 64 profiles on App Store Connect can outlast the default 60 seconds.
        let (data, _) = try await send(
            "POST", "jobs/\(jobID.uuidString)/provisioning", body: request, timeout: Self.provisioningTimeout)
        return try JSONCoding.decoder.decode(JobProvisioning.self, from: data)
    }

    /// How long the server may take to answer a provisioning request.
    static let provisioningTimeout: TimeInterval = 300

    // MARK: - Plumbing

    private struct Empty: Encodable {}

    private func send(
        _ method: String, _ path: String, query: [URLQueryItem] = [], timeout: TimeInterval? = nil
    ) async throws -> (Data, Int) {
        try await send(method, path, body: Empty?.none, query: query, timeout: timeout)
    }

    private func send<Body: Encodable>(
        _ method: String, _ path: String, body: Body?, query: [URLQueryItem] = [], timeout: TimeInterval? = nil
    ) async throws -> (Data, Int) {
        var request = request(method, path, query: query)
        if let timeout { request.timeoutInterval = timeout }
        if let body {
            request.httpBody = try JSONCoding.encoder.encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await Self.retryingLostConnection { try await session.data(for: request) }
        return (data, try Self.check(response, method: method, path: path))
    }

    /// Runs `operation` again once when the connection it was sent on had already been closed. URLSession reuses
    /// idle connections, and a guest's relay serves one request per connection: the next request on that connection
    /// fails with `networkConnectionLost` before the server ever sees it.
    static func retryingLostConnection<T>(_ operation: () async throws -> T) async throws -> T {
        do {
            return try await operation()
        } catch let error as URLError where error.code == .networkConnectionLost {
            return try await operation()
        }
    }

    /// `path` is already percent-encoded (fixed words, UUIDs and `APIPath.segment(_:)` output).
    private func request(_ method: String, _ path: String, query: [URLQueryItem] = []) -> URLRequest {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) ?? URLComponents()
        var root = components.percentEncodedPath
        while root.hasSuffix("/") { root.removeLast() }
        components.percentEncodedPath = root + "/api/v1/worker/" + path
        components.queryItems = query.isEmpty ? nil : query
        var request = URLRequest(url: components.url ?? baseURL)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    private static func check(_ response: URLResponse, method: String, path: String) throws -> Int {
        guard let http = response as? HTTPURLResponse else { throw ServerConnectionError.notHTTP(path: path) }
        guard (200..<300).contains(http.statusCode) else {
            throw ServerConnectionError.status(http.statusCode, method: method, path: path)
        }
        return http.statusCode
    }
}
