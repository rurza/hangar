import CryptoKit
import Foundation
import Security

/// A signing identity (certificate and private key) found in this user's keychains: Apple Development or Developer ID
/// Application. What it says about itself, never the key.
public struct KeychainIdentity: Codable, Equatable, Sendable {
    /// The certificate's SHA-1, upper-case hex: what `security find-identity` prints and what picks it for export.
    public var sha1: String
    /// The certificate's common name, "Apple Development: Jane Doe (AB12CD34EF)".
    public var name: String
    /// The team (the subject's organizational unit), nil when the certificate does not name one.
    public var teamID: String?
    public var expiresAt: Date

    public init(sha1: String, name: String, teamID: String?, expiresAt: Date) {
        self.sha1 = sha1
        self.name = name
        self.teamID = teamID
        self.expiresAt = expiresAt
    }
}

/// `POST /signing/keychain/import`: the identity to export and import, by SHA-1, from the server Mac's keychain, or
/// with `machineID` from that machine's (its worker exports it).
public struct ImportKeychainIdentityRequest: Codable, Equatable, Sendable {
    public var sha1: String
    public var machineID: UUID?
    /// Which of the server's identities it becomes; absent (as an older client sends) means development.
    public var kind: SigningIdentityKind?

    public init(sha1: String, machineID: UUID? = nil, kind: SigningIdentityKind? = nil) {
        self.sha1 = sha1
        self.machineID = machineID
        self.kind = kind
    }
}

/// An import from a machine's keychain: asked of its worker at its next heartbeat, then exported there (macOS asks on
/// that Mac) and imported. `GET /signing/keychain/imports/{id}`.
public struct KeychainImport: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable {
        /// Waiting for the worker's next heartbeat (up to 30 s).
        case waiting
        /// The worker has it: macOS is asking on that Mac.
        case exporting
        case succeeded
        case failed
    }

    public var id: UUID
    public var machineID: UUID
    public var machineName: String
    public var sha1: String
    public var state: State
    /// Why it failed.
    public var message: String?
    /// The server's certificate once imported.
    public var status: SigningStatus?
    /// Which of the server's identities it becomes; absent from an older server, which only knows development.
    public var kind: SigningIdentityKind?

    public init(
        id: UUID, machineID: UUID, machineName: String, sha1: String, state: State, message: String? = nil,
        status: SigningStatus? = nil, kind: SigningIdentityKind? = nil
    ) {
        self.kind = kind
        self.id = id
        self.machineID = machineID
        self.machineName = machineName
        self.sha1 = sha1
        self.state = state
        self.message = message
        self.status = status
    }
}

public enum KeychainIdentityError: Error, Equatable, CustomStringConvertible {
    case notFound(String)
    /// The keychain refused the export: the prompt was denied, or there is no one to answer it (an SSH session).
    case exportRefused(OSStatus)
    case failed(String, OSStatus)

    public var description: String {
        switch self {
        case .notFound(let sha1):
            "No signing identity with SHA-1 \(sha1) is in this Mac’s keychain."
        case .exportRefused:
            "The keychain did not allow the export. Run it in a session on the Mac itself (not over SSH) and click "
                + "Allow (or Always Allow) when macOS asks about the private key."
        case .failed(let what, let status):
            "Could not \(what): \(SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)")."
        }
    }
}

/// Where signing identities are looked up and exported. The seam tests replace.
public protocol KeychainIdentitySource: Sendable {
    /// The unexpired identities of `kind`, newest expiry first, each once.
    func identities(_ kind: SigningIdentityKind, now: Date) throws -> [KeychainIdentity]
    /// The identity as a `.p12` under `password`. macOS asks the user to allow exporting the private key.
    func exportP12(sha1: String, password: String) throws -> Data
}

extension KeychainIdentitySource {
    public func developmentIdentities(now: Date) throws -> [KeychainIdentity] { try identities(.development, now: now) }
}

/// The keychains in this user's search list (the login keychain), through the Security framework. A keychain that holds
/// Hangar's Developer ID certificate for an export (`ExportKeychainName`) is on that list too, and left out: the
/// certificate is not this Mac's, and is gone when the export ends.
public struct LoginKeychainIdentities: KeychainIdentitySource {
    public init() {}

    public func identities(_ kind: SigningIdentityKind, now: Date) throws -> [KeychainIdentity] {
        var seen = Set<String>()
        return try Self.allIdentities()
            .compactMap { identity -> KeychainIdentity? in
                guard let info = Self.describe(identity), kind.includes(commonName: info.name), info.expiresAt > now,
                    seen.insert(info.sha1).inserted
                else { return nil }
                return info
            }
            .sorted { $0.expiresAt > $1.expiresAt }
    }

    public func exportP12(sha1: String, password: String) throws -> Data {
        let wanted = sha1.uppercased()
        guard let identity = try Self.allIdentities().first(where: { Self.describe($0)?.sha1 == wanted }) else {
            throw KeychainIdentityError.notFound(wanted)
        }
        var parameters = SecItemImportExportKeyParameters()
        parameters.version = UInt32(SEC_KEY_IMPORT_EXPORT_PARAMS_VERSION)
        let passphrase = password as CFString
        parameters.passphrase = Unmanaged.passUnretained(passphrase)
        var exported: CFData?
        let status = withExtendedLifetime(passphrase) {
            SecItemExport(identity, .formatPKCS12, [], &parameters, &exported)
        }
        switch status {
        case errSecSuccess:
            guard let exported else { throw KeychainIdentityError.failed("export the identity", status) }
            return exported as Data
        case errSecUserCanceled, errSecAuthFailed, errSecInteractionNotAllowed, errSecInteractionRequired:
            throw KeychainIdentityError.exportRefused(status)
        default:
            throw KeychainIdentityError.failed("export the identity", status)
        }
    }

    private static func allIdentities() throws -> [SecIdentity] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassIdentity, kSecMatchLimit: kSecMatchLimitAll, kSecReturnRef: true,
        ]
        let files: any KeychainFiles = LegacyKeychainFiles()
        if let own = files.withoutExports() { query[kSecMatchSearchList] = own }
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw KeychainIdentityError.failed("read the keychain", status) }
        // Bridged, a CFArray of SecIdentity: casting each element with `as!` always succeeds for CF types.
        return (result as? [Any] ?? []).map { $0 as! SecIdentity }
    }

    private static func describe(_ identity: SecIdentity) -> KeychainIdentity? {
        var certificate: SecCertificate?
        guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess, let certificate,
            let name = SecCertificateCopySubjectSummary(certificate) as String?
        else { return nil }
        let der = SecCertificateCopyData(certificate) as Data
        let sha1 = Insecure.SHA1.hash(data: der).map { String(format: "%02X", $0) }.joined()
        let keys = [kSecOIDX509V1SubjectName, kSecOIDX509V1ValidityNotAfter] as CFArray
        let values = SecCertificateCopyValues(certificate, keys, nil) as? [CFString: [CFString: Any]] ?? [:]
        guard let notAfter = values[kSecOIDX509V1ValidityNotAfter]?[kSecPropertyKeyValue] as? NSNumber else { return nil }
        let subject = values[kSecOIDX509V1SubjectName]?[kSecPropertyKeyValue] as? [[CFString: Any]] ?? []
        let teamID = subject.first { ($0[kSecPropertyKeyLabel] as? String) == "2.5.4.11" }?[kSecPropertyKeyValue] as? String
        return KeychainIdentity(
            sha1: sha1, name: name, teamID: teamID,
            expiresAt: Date(timeIntervalSinceReferenceDate: notAfter.doubleValue))
    }
}

/// The keychain files on the search list. Apple deprecated these calls and has no others; behind a protocol they do
/// not warn at every build.
private protocol KeychainFiles {
    /// The search list without the keychains of exports; nil when it has none, so the usual search does.
    func withoutExports() -> [SecKeychain]?
}

private struct LegacyKeychainFiles: KeychainFiles {
    @available(macOS, deprecated: 10.10)
    func withoutExports() -> [SecKeychain]? {
        var list: CFArray?
        guard SecKeychainCopySearchList(&list) == errSecSuccess, let keychains = list as? [SecKeychain] else { return nil }
        let own = keychains.filter { keychain in
            var length = UInt32(PATH_MAX)
            var path = [CChar](repeating: 0, count: Int(length))
            guard SecKeychainGetPath(keychain, &length, &path) == errSecSuccess else { return true }
            return !ExportKeychainName.matches(path: String(decoding: path.prefix(Int(length)).map(UInt8.init(bitPattern:)), as: UTF8.self))
        }
        return own.count < keychains.count ? own : nil
    }
}

extension KeychainIdentity {
    /// The identities `selector` names: a SHA-1 (or its start, 6 characters or more) or a part of the name. All of
    /// them when it is nil.
    public static func matching(_ selector: String?, in identities: [KeychainIdentity]) -> [KeychainIdentity] {
        guard let selector = selector?.trimmingCharacters(in: .whitespaces), !selector.isEmpty else { return identities }
        let upper = selector.uppercased()
        if upper.count >= 6, upper.allSatisfy(\.isHexDigit) {
            let bySHA = identities.filter { $0.sha1.hasPrefix(upper) }
            if !bySHA.isEmpty { return bySHA }
        }
        return identities.filter { $0.name.localizedCaseInsensitiveContains(selector) || $0.teamID == selector }
    }
}

/// A random password for a `.p12` that only lives between an export and its import.
public func randomP12Password() -> String {
    var bytes = [UInt8](repeating: 0, count: 24)
    _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
    return Data(bytes).base64EncodedString()
}
