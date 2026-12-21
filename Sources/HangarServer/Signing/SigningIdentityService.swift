import Foundation
import HangarAppStoreConnect
import HangarCore
import Logging

/// One of the server's signing identities, by its repository's kind: the Apple Development identity every VM archive
/// signs with (VM builds design, *Signing*), or the owner's Developer ID identity, for exports on Macs without their
/// own (Developer ID signing design). A Developer ID identity is only ever imported and removed: Apple allows few of
/// them, and revoking one breaks apps already shipped. The rest is about the development one.
///
/// Hangar creates a certificate only when the owner asks (Settings › Signing, `hangar signing create`), never from a
/// job, a worker or an MCP tool, and at most once:
/// - a valid identity refuses another (409 `signing_identity_exists`) until it is within 30 days of expiring;
/// - renewing creates the new certificate, switches to it, then revokes the old one only if Hangar created it, by
///   the App Store Connect ID it stored, never any other certificate;
/// - whatever happens, at most one certificate per 24 hours (429 `signing_rate_limited`).
/// Importing a `.p12` the owner already has creates nothing at Apple.
public actor SigningIdentityService {
    public static let renewalWindow: TimeInterval = TimeInterval(SigningStatus.renewalWindowDays) * 86_400
    public static let creationInterval: TimeInterval = 86_400

    nonisolated let repository: SigningIdentityRepository
    let crypto: SigningCrypto
    /// The configured App Store Connect key, nil when there is none; read on every use.
    let credentials: @Sendable () throws -> ASCCredentials?
    let factory: @Sendable (ASCCredentials) -> any AppStoreConnectClient
    /// Finds what issued an imported Developer ID certificate, to store it along.
    let issuers: CertificateIssuers
    let now: @Sendable () -> Date
    private let logger = Logger(label: "app.hangar.server.signing")
    /// Set while a create, import or remove runs: the actor is reentrant across its awaits, so a second request
    /// would otherwise see the identity as it was before the first one finished.
    private var busy = false

    nonisolated var kind: SigningIdentityKind { repository.kind }

    init(
        repository: SigningIdentityRepository, crypto: SigningCrypto,
        credentials: @escaping @Sendable () throws -> ASCCredentials?,
        factory: @escaping @Sendable (ASCCredentials) -> any AppStoreConnectClient,
        issuers: @escaping CertificateIssuers, now: @escaping @Sendable () -> Date
    ) {
        self.issuers = issuers
        self.repository = repository
        self.crypto = crypto
        self.credentials = credentials
        self.factory = factory
        self.now = now
    }

    // MARK: Reading

    public nonisolated func status() throws -> SigningStatus {
        let info = try repository.info()
        guard kind == .development else {
            return SigningStatus(
                state: Self.state(of: info, now: now()), identity: info, canCreate: false,
                createBlockedReason: "Hangar does not create Developer ID certificates. Import one you have.")
        }
        return Self.status(info: info, lastCreation: try repository.lastCreation(), now: now())
    }

    private static func state(of info: SigningIdentityInfo?, now: Date) -> SigningStatus.State {
        guard let info else { return .none }
        if info.expiresAt <= now { return .expired }
        return info.expiresAt.timeIntervalSince(now) <= renewalWindow ? .expiring : .active
    }

    static func status(info: SigningIdentityInfo?, lastCreation: Date?, now: Date) -> SigningStatus {
        let state = state(of: info, now: now)
        let next = lastCreation.map { $0.addingTimeInterval(creationInterval) }.flatMap { $0 > now ? $0 : nil }
        var blocked: String?
        if state == .active, let info {
            blocked = "Hangar's signing certificate is valid until \(day(info.expiresAt)); it can be renewed from \(day(info.expiresAt.addingTimeInterval(-renewalWindow)))."
        } else if let next {
            blocked = "Hangar created a certificate less than 24 hours ago; the next one is possible from \(time(next))."
        }
        return SigningStatus(
            state: state, identity: info, canCreate: blocked == nil, createBlockedReason: blocked, nextCreationAt: next)
    }

    /// Why a job cannot sign with this identity right now; nil when it can. `teamID` is the team a Developer ID
    /// export's workflow names; without one any team will do.
    public nonisolated func jobProblem(teamID: String? = nil) -> String? {
        let info = try? repository.info()
        switch kind {
        case .development:
            guard let info else {
                return "Hangar has no signing certificate for VM archives: create or import one in Settings › Signing"
            }
            guard info.expiresAt <= now() else { return nil }
            return "Hangar's signing certificate expired on \(Self.day(info.expiresAt)): renew it in Settings › Signing"
        case .developerID:
            let wanted = "no Developer ID certificate" + (teamID.map { " for team \($0)" } ?? "")
            guard let info else { return "\(wanted): import one in Settings › Signing" }
            if let teamID, info.teamID != teamID {
                return "\(wanted): the one in Settings › Signing is for team \(info.teamID ?? "unknown")"
            }
            guard info.expiresAt <= now() else { return nil }
            return "Hangar's Developer ID certificate expired on \(Self.day(info.expiresAt)): import a new one in Settings › Signing"
        }
    }

    /// The identity for a job to sign with; nil when there is none, it has expired or it is another team's.
    public nonisolated func jobIdentity(teamID: String? = nil) throws -> JobSigningIdentity? {
        guard let info = try repository.info(), info.expiresAt > now(), teamID == nil || info.teamID == teamID
        else { return nil }
        return try repository.identity()
    }

    // MARK: Changing

    /// Create or Renew: one `DEVELOPMENT` certificate through App Store Connect. The only path that creates one.
    public func create() async throws -> SigningCreateResponse {
        guard kind == .development else {
            throw APIError(code: "invalid_request", message: "Hangar does not create Developer ID certificates.")
        }
        try begin()
        defer { busy = false }
        let started = now()
        let existing = try repository.info()
        let current = Self.status(info: existing, lastCreation: try repository.lastCreation(), now: started)
        if current.state == .active {
            throw APIError(code: "signing_identity_exists", message: current.createBlockedReason ?? "Hangar already has a signing certificate.")
        }
        if current.nextCreationAt != nil {
            throw APIError(code: "signing_rate_limited", message: current.createBlockedReason ?? "Try again tomorrow.")
        }
        guard let credentials = try credentials() else {
            throw APIError(code: "asc_not_configured", message: "Set the App Store Connect key in Settings first.")
        }
        guard credentials.issuerID != nil else {
            throw APIError(
                code: "team_key_required",
                message: "Creating a certificate needs a team App Store Connect key (with an issuer ID): individual keys cannot manage certificates.")
        }
        let client = factory(credentials)

        let (workspace, csr) = try await crypto.makeKeyAndCSR()
        defer { workspace.remove() }
        // Recorded before asking: if the answer is lost, the guard still counts the certificate that may exist.
        let creation = try repository.recordCreation(at: started)
        let certificate: ASCCertificate
        do {
            certificate = try await client.createCertificate(type: .development, csrPEM: csr)
        } catch ASCError.http(let status, let body) where (400..<500).contains(status) {
            // A definite refusal: nothing was created.
            try? repository.forgetCreation(creation)
            throw APIError(code: "asc_refused", message: "App Store Connect refused to create the certificate (HTTP \(status)): \(Self.detail(body))")
        }
        try repository.setCreationCertificate(creation, ascCertificateID: certificate.id)
        logger.notice("App Store Connect created development certificate \(certificate.id)")

        let facts = try CertificateFacts(der: certificate.content)
        let identity = try await crypto.makeP12(workspace, certificate: certificate.content, friendlyName: facts.commonName)
        let info = SigningIdentityInfo(
            name: facts.commonName, teamID: facts.teamID, serialNumber: certificate.serialNumber ?? facts.serialNumber,
            expiresAt: facts.notAfter, createdAt: started, origin: .created, ascCertificateID: certificate.id)
        try repository.save(identity, info: info)

        // The switch is done; now the old certificate, only if Hangar made it, by its own stored ID.
        var revoked: String?
        var revokeProblem: String?
        if let old = existing, old.origin == .created, let oldID = old.ascCertificateID, oldID != certificate.id {
            do {
                try await client.revokeCertificate(id: oldID)
                revoked = oldID
                logger.notice("revoked the previous Hangar development certificate \(oldID)")
            } catch {
                revokeProblem = "The old certificate (\(oldID)) could not be revoked: \(error). It stays valid until \(Self.day(old.expiresAt)); revoke it in the Apple Developer website if you like."
                logger.warning("could not revoke the previous Hangar development certificate \(oldID): \(error)")
            }
        }
        return SigningCreateResponse(status: try status(), revokedCertificateID: revoked, revokeProblem: revokeProblem)
    }

    /// Adopts an identity the owner already has. Creates nothing at Apple and never revokes it later.
    public func importIdentity(p12: Data, password: String) async throws -> SigningStatus {
        try begin()
        defer { busy = false }
        try requireNoneStored()
        guard !p12.isEmpty, p12.count <= 64 * 1024 else {
            throw APIError(code: "invalid_identity", message: "Choose a .p12 file exported from Keychain Access.")
        }
        let identity: JobSigningIdentity
        let facts: CertificateFacts
        do {
            let (workspace, certificate) = try await crypto.open(p12: p12, password: password)
            defer { workspace.remove() }
            facts = try CertificateFacts(der: certificate)
            try check(facts)
            // Last, so nothing goes over the network for a certificate that is refused anyway.
            let chain = kind == .developerID
                ? try await issuerChain(of: certificate, in: workspace, password: password) : []
            identity = try await crypto.makeP12(
                workspace, certificate: certificate, friendlyName: facts.commonName, issuers: chain)
        } catch let error as SigningCryptoError {
            throw APIError(code: "invalid_identity", message: error.description)
        }
        try repository.save(
            identity,
            info: SigningIdentityInfo(
                name: facts.commonName, teamID: facts.teamID, serialNumber: facts.serialNumber, expiresAt: facts.notAfter,
                createdAt: now(), origin: .imported))
        logger.notice("imported a \(kind.rawValue) identity: \(facts.commonName)")
        return try status()
    }

    /// 409 while an identity is stored; also asked before macOS prompts for a key that would then be refused.
    nonisolated func requireNoneStored() throws {
        guard let existing = try repository.info() else { return }
        let what = kind == .developerID ? "Developer ID" : "signing"
        throw APIError(
            code: "signing_identity_exists",
            message: "Hangar already has a \(what) certificate (\(existing.name)). Remove it first to use another.")
    }

    /// Whether this certificate can be this identity at all.
    private func check(_ facts: CertificateFacts) throws {
        guard kind.includes(commonName: facts.commonName) else {
            throw APIError(code: "invalid_identity", message: Self.wrongKind(facts.commonName, for: kind))
        }
        guard facts.notAfter > now() else {
            throw APIError(code: "invalid_identity", message: "This certificate expired on \(Self.day(facts.notAfter)).")
        }
        // Without it no export could be matched to the certificate.
        if kind == .developerID, facts.teamID?.isEmpty ?? true {
            throw APIError(code: "invalid_identity", message: "This certificate does not name its team, so Hangar cannot use it.")
        }
    }

    /// Why a certificate cannot be the `kind` identity, and where it belongs when that is the other one.
    private static func wrongKind(_ name: String, for kind: SigningIdentityKind) -> String {
        switch kind {
        case .development where SigningIdentityKind.developerID.includes(commonName: name):
            "“\(name)” is a Developer ID certificate, and this one is for VM builds. Import it as the Developer ID certificate in Settings › Signing."
        case .development:
            "“\(name)” is not an Apple Development certificate. App Store signing stays with App Store Connect."
        case .developerID where SigningIdentityKind.development.includes(commonName: name):
            "“\(name)” is an Apple Development certificate, not a Developer ID one. Import it as the certificate for VM builds in Settings › Signing."
        case .developerID:
            "“\(name)” is not a Developer ID Application certificate."
        }
    }

    private func issuerChain(of certificate: Data, in workspace: SigningWorkspace, password: String) async throws -> [Data] {
        let chain = try await issuers(certificate, try await crypto.otherCertificates(in: workspace, password: password))
        guard !chain.isEmpty else {
            throw APIError(
                code: "invalid_identity",
                message: "Hangar could not find the Apple certificate that issued this one, and other Macs cannot sign without it. Check that the server's Mac is online, then try again.")
        }
        return chain
    }

    /// Deletes the stored copy. Revokes nothing: the certificate stays valid at Apple.
    public func remove() throws -> SigningStatus {
        try begin()
        defer { busy = false }
        if try repository.remove() { logger.notice("removed the stored \(kind.rawValue) identity (not revoked)") }
        return try status()
    }

    private func begin() throws {
        guard !busy else {
            throw APIError(code: "signing_busy", message: "Another change to the signing certificate is in progress.")
        }
        busy = true
    }

    // MARK: Copy

    /// App Store Connect's first error detail, else its body, shortened.
    static func detail(_ body: String) -> String {
        struct Errors: Decodable {
            struct Item: Decodable { var detail: String? }
            var errors: [Item]
        }
        let text = (try? JSONDecoder().decode(Errors.self, from: Data(body.utf8)))?.errors.first?.detail ?? body
        return String(text.prefix(300))
    }

    static func day(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "d MMM yyyy"
        return formatter.string(from: date)
    }

    static func time(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "d MMM yyyy, HH:mm 'UTC'"
        return formatter.string(from: date)
    }
}
