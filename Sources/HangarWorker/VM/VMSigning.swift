import Foundation
import HangarCore

/// An optional per-worker override of the server's Apple Development identity for VM builds (VM builds design,
/// *Signing*). The server's one identity (Settings › Signing) comes with each VM archive's assignment; when this worker
/// holds its own, as a `.p12` and its password in two 0600 files next to its configuration, that one goes into the
/// job's VM instead. Never one per VM or per job: Apple limits development certificates per team.
public struct VMIdentityStore: Sendable, Equatable {
    public static let fileName = "vm-identity.p12"
    public static let passwordFileName = "vm-identity-password"

    public var file: String
    public var passwordFile: String

    public init(dataDirectory: String) {
        file = dataDirectory + "/" + Self.fileName
        passwordFile = dataDirectory + "/" + Self.passwordFileName
    }

    public var exists: Bool { FileManager.default.fileExists(atPath: file) && FileManager.default.fileExists(atPath: passwordFile) }

    /// Stores a `.p12` and its password, each 0600.
    public func save(p12: Data, password: SensitiveText) throws {
        try SecretFile.write(p12, to: file)
        try SecretFile.write(Data(password.value.utf8), to: passwordFile)
    }

    /// Nil when there is none.
    public func load() throws -> GuestIdentity? {
        guard exists else { return nil }
        guard let p12 = FileManager.default.contents(atPath: file),
            let password = try? String(contentsOfFile: passwordFile, encoding: .utf8)
        else { throw VMStorageError.unreadable(file) }
        return GuestIdentity(p12: p12, password: password.trimmingCharacters(in: .newlines))
    }

    public func remove() {
        try? FileManager.default.removeItem(atPath: file)
        try? FileManager.default.removeItem(atPath: passwordFile)
    }

    /// A double-quoted word for `security -i`, which splits on spaces and honours `"` and `\`.
    static func quoted(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}

/// The identity as it travels to a guest, inside the job bundle on the SSH session's standard input.
public struct GuestIdentity: Codable, Equatable, Sendable, CustomStringConvertible {
    public var p12: Data
    public var password: String

    public init(p12: Data, password: String) {
        self.p12 = p12
        self.password = password
    }

    public var description: String { "<identity>" }
}

/// The job's keychain inside the guest (security review 2026-11-06, H1): created with a random password that stays in
/// the guest worker's memory (never in a file the build user's scripts could read), the identity imported so its
/// private key cannot be exported (`IdentityImport`), codesign allowed, made the default. It lives on the clone and
/// goes with it. Build code can still sign with the key during the job, which the VM design accepts; it can no longer
/// take it away. Every intermediate file is deleted before the job's first script runs.
public enum GuestKeychain {
    /// Creates `<directory>/job.keychain-db` and returns it as a `JobKeychain` with its password in memory, which the
    /// job's `JobRunner` unlocks and keeps first on the search list.
    public static func install(
        _ identity: GuestIdentity?, directory: String, runner: any ProcessRunner,
        password: SensitiveText = RandomPasswordGenerator().generate()
    ) async throws -> JobKeychain {
        try FileManager.default.createDirectory(
            atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let keychain = JobKeychain(path: directory + "/job.keychain-db", password: password)
        try await keychain.create(runner: runner)
        try await keychain.prepare(runner: runner)
        if let identity {
            try await IdentityImport.run(
                p12: identity.p12, password: identity.password, into: keychain, directory: directory, runner: runner)
        }
        return keychain
    }
}

/// A file only its owner reads: created 0600 without following a symlink, replaced in place.
enum SecretFile {
    static func write(_ data: Data, to path: String) throws {
        let descriptor = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw SecretsError.io(path: path, errno: errno) }
        defer { close(descriptor) }
        guard fchmod(descriptor, 0o600) == 0 else { throw SecretsError.io(path: path, errno: errno) }
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = Foundation.write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw SecretsError.io(path: path, errno: errno)
                }
                offset += written
            }
        }
    }
}
