import Foundation
import HangarCore

/// Puts a signing identity into a keychain of Hangar's own so that its private key can be used there but not taken out.
///
/// `security import -x` is ignored for a `.p12` (tested on macOS 27.2: the key exported again byte for byte), so the
/// `.p12` is split with `/usr/bin/openssl` first: the private key is imported on its own as a PKCS#1 PEM with `-x`
/// and only codesign in its access list, then the certificates, all of them: the one that issued it may be missing on
/// this Mac. A later `security export` of the key fails with "The contents of this item cannot be retrieved".
enum IdentityImport {
    /// `directory` (0700) holds the intermediate files: 0600, and deleted however the import ends.
    static func run(
        p12 data: Data, password: String, into keychain: JobKeychain, directory: String, runner: any ProcessRunner
    ) async throws {
        let p12 = directory + "/identity.p12"
        let pkcs8 = directory + "/identity-key-pkcs8.pem"
        let key = directory + "/identity-key.pem"
        let certificates = directory + "/identity-certificates.pem"
        defer { for file in [p12, pkcs8, key, certificates] { try? FileManager.default.removeItem(atPath: file) } }
        try SecretFile.write(data, to: p12)
        let passphrase = SensitiveText(password + "\n")
        try await openssl(["pkcs12", "-in", p12, "-nocerts", "-nodes", "-passin", "stdin", "-out", pkcs8], input: passphrase, "read the identity's key", runner: runner)
        try await openssl(["rsa", "-in", pkcs8, "-out", key], input: nil, "convert the identity's key", runner: runner)
        try await openssl(["pkcs12", "-in", p12, "-nokeys", "-passin", "stdin", "-out", certificates], input: passphrase, "read the identity's certificates", runner: runner)
        for file in [key, certificates] where FileManager.default.fileExists(atPath: file) { chmod(file, 0o600) }
        try await JobKeychain.interactive(
            "security import (key)",
            SensitiveText("import \(VMIdentityStore.quoted(key)) -k \(VMIdentityStore.quoted(keychain.path)) -t priv -f openssl -x -T /usr/bin/codesign\n"),
            runner: runner)
        try await JobKeychain.interactive(
            "security import (certificates)",
            SensitiveText("import \(VMIdentityStore.quoted(certificates)) -k \(VMIdentityStore.quoted(keychain.path)) -t cert -f pemseq\n"),
            runner: runner, tolerating: "already exists")
        try await keychain.allowCodesign(runner: runner)
    }

    private static func openssl(
        _ arguments: [String], input: SensitiveText?, _ what: String, runner: any ProcessRunner
    ) async throws {
        let outcome = try await runner.run(
            ProcessCommand(executable: "/usr/bin/openssl", arguments: arguments, environment: JobKeychain.environment, standardInput: input),
            onLine: { _ in })
        guard outcome.exitCode == 0 else { throw JobKeychainError.failed("openssl (\(what))", exitCode: outcome.exitCode) }
    }
}
