import ArgumentParser
import Foundation
import HangarClient
import HangarCore

/// The two certificates the server keeps: the Apple Development one VM archives sign with, and under `developer-id`
/// the owner's Developer ID one, for Macs without their own.
struct Signing: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Show, create, import or remove the server's signing certificates.",
        discussion: """
            VM archives sign with one Apple Development identity kept on the server. Hangar creates it only when you \
            ask, through the App Store Connect team key, or you import a .p12 you already have. App Store exports need \
            no certificate here: App Store Connect signs them. Developer ID exports do need one: a Mac that has none \
            of its own uses the one you import with `hangar signing developer-id`.
            """,
        subcommands: [Show.self, Create.self, Import.self, Remove.self, DeveloperID.self], defaultSubcommand: Show.self)

    static let createExplanation = """
        This creates one Apple Development certificate for your team through the App Store Connect API. VM builds \
        sign development archives with it; it does not touch your apps, your other certificates or distribution \
        signing. Hangar creates no more until it is within 30 days of expiring.
        """

    struct Show: HangarCommand {
        static let configuration = CommandConfiguration(commandName: "status", abstract: "Show the signing certificate for VM builds.")
        @OptionGroup var global: GlobalOptions

        func run(_ cli: CLI) async throws { try await cli.showCertificate(.development) }
    }

    struct Create: HangarCommand {
        static let configuration = CommandConfiguration(
            abstract: "Create Hangar's signing certificate, or renew it in its last 30 days.",
            discussion: createExplanation + " Renewing revokes the old certificate only if Hangar created it.")
        @OptionGroup var global: GlobalOptions
        @Flag(help: "Confirm: create the certificate.") var yes = false

        func run(_ cli: CLI) async throws {
            guard yes else {
                cli.printError(createExplanation)
                throw CLIError("run again with --yes to create it")
            }
            let response = try await cli.api.createSigningCertificate()
            if cli.json { return try cli.printJSON(response) }
            cli.print("Created Hangar's signing certificate.")
            cli.print(SigningIdentityKind.development.render(response.status, timeZone: cli.timeZone))
            if let revoked = response.revokedCertificateID { cli.print("Revoked the previous Hangar certificate \(revoked).") }
            if let problem = response.revokeProblem { cli.printError("warning: \(problem)") }
        }
    }

    struct Import: HangarCommand {
        static let configuration = CommandConfiguration(
            abstract: "Use a .p12 you already have, or an identity from this Mac's keychain; creates nothing.",
            discussion: IdentitySource.discussion(.development))
        @OptionGroup var global: GlobalOptions
        @OptionGroup var source: IdentitySource

        func run(_ cli: CLI) async throws { try await cli.importCertificate(.development, from: source) }
    }

    struct Remove: HangarCommand {
        static let configuration = CommandConfiguration(
            abstract: "Delete the server's stored copy. The certificate is not revoked.")
        @OptionGroup var global: GlobalOptions
        @Flag(help: "Confirm: delete the stored copy.") var yes = false

        func run(_ cli: CLI) async throws { try await cli.removeCertificate(.development, yes: yes) }
    }

    /// Imported and removed only: Hangar never creates or revokes a Developer ID certificate.
    struct DeveloperID: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "developer-id",
            abstract: "Show, import or remove the Developer ID certificate for apps shared outside the App Store.",
            discussion: """
                Import yours once and every Mac in Hangar can export Developer ID apps. A Mac without its own \
                certificate gets this one for the export, and it is deleted from that Mac right after.

                \(whenUsed)
                """,
            subcommands: [Show.self, Import.self, Remove.self], defaultSubcommand: Show.self)

        static let whenUsed = """
            Hangar uses it only with a team App Store Connect key (with an issuer ID). With an individual key, the \
            Apple account in the Mac's Xcode signs Developer ID apps.
            """

        struct Show: HangarCommand {
            static let configuration = CommandConfiguration(
                commandName: "status", abstract: "Show the Developer ID certificate.", discussion: whenUsed)
            @OptionGroup var global: GlobalOptions

            func run(_ cli: CLI) async throws { try await cli.showCertificate(.developerID) }
        }

        struct Import: HangarCommand {
            static let configuration = CommandConfiguration(
                abstract: "Give Hangar your certificate, from a .p12 or this Mac's keychain.",
                discussion: IdentitySource.discussion(.developerID))
            @OptionGroup var global: GlobalOptions
            @OptionGroup var source: IdentitySource

            func run(_ cli: CLI) async throws { try await cli.importCertificate(.developerID, from: source) }
        }

        struct Remove: HangarCommand {
            static let configuration = CommandConfiguration(
                abstract: "Delete the server's stored copy. The certificate is not revoked.")
            @OptionGroup var global: GlobalOptions
            @Flag(help: "Confirm: delete the stored copy.") var yes = false

            func run(_ cli: CLI) async throws { try await cli.removeCertificate(.developerID, yes: yes) }
        }
    }
}

// MARK: Shared by both certificates

extension CLI {
    fileprivate func showCertificate(_ kind: SigningIdentityKind) async throws {
        let status = try await api.signingStatus(kind)
        if json { return try printJSON(status) }
        print(kind.render(status, timeZone: timeZone))
    }

    fileprivate func importCertificate(_ kind: SigningIdentityKind, from source: IdentitySource) async throws {
        let (p12, password) = try source.read(kind, self)
        let status = try await api.importSigningIdentity(kind, p12: p12, password: password)
        if json { return try printJSON(status) }
        print("Imported the \(kind.certificate).")
        print(kind.render(status, timeZone: timeZone))
    }

    fileprivate func removeCertificate(_ kind: SigningIdentityKind, yes: Bool) async throws {
        guard yes else {
            printError(kind.removeExplanation)
            throw CLIError("run again with --yes to remove it")
        }
        let status = try await api.removeSigningIdentity(kind)
        if json { return try printJSON(status) }
        print("Removed the stored \(kind.certificate) (not revoked).")
    }
}

/// Where `import` takes the identity from: a `.p12` file, or this Mac's keychain.
struct IdentitySource: ParsableArguments {
    @Argument(help: "The .p12 file exported from Keychain Access.") var file: String?
    @Flag(help: "Export the identity from this Mac's keychain instead of reading a file.") var keychain = false
    @Option(help: "With --keychain: the identity's SHA-1 (or its start), team ID or part of its name.") var identity: String?

    static func discussion(_ kind: SigningIdentityKind) -> String {
        """
        With a file: \(kind.article) \(kind.appleName) certificate with its key, exported from Keychain Access. The \
        password comes from HANGAR_P12_PASSWORD, else from stdin.

        With --keychain: the \(kind.appleName) identities in this Mac's keychain (run it on the Mac that has \
        the certificate, in its own session: macOS asks once to allow exporting the private key). With one, \
        it is used; with several, --identity picks one by SHA-1 (or its start), team ID or part of its name. \
        Nothing is written to disk.

        The server keeps the identity sealed and packs it under a password of its own.
        """
    }

    func validate() throws {
        if keychain, file != nil { throw ValidationError("Give a .p12 file or --keychain, not both.") }
        if !keychain, file == nil { throw ValidationError("Give the .p12 file, or --keychain to use this Mac's keychain.") }
        if identity != nil, !keychain { throw ValidationError("--identity goes with --keychain.") }
    }

    fileprivate func read(_ kind: SigningIdentityKind, _ cli: CLI) throws -> (p12: Data, password: String) {
        if keychain {
            let source = LoginKeychainIdentities()
            let chosen = try Self.choose(
                identity, from: try source.identities(kind, now: Date()), kind: kind, timeZone: cli.timeZone)
            cli.printError("Exporting \(chosen.name) from the keychain; allow it if macOS asks about the private key.")
            let password = randomP12Password()
            do { return (try source.exportP12(sha1: chosen.sha1, password: password), password) } catch let error as KeychainIdentityError {
                throw CLIError(error.description)
            }
        }
        guard let file, let contents = FileManager.default.contents(atPath: file) else {
            throw CLIError("cannot read \(file ?? "the file")")
        }
        let password = try cli.context.environment["HANGAR_P12_PASSWORD"]
            ?? SecretInput.read(
                value: nil, file: nil, console: cli.console,
                prompt: "Password for \((file as NSString).lastPathComponent): ")
        return (contents, password)
    }

    /// The one identity `selector` names among `identities`, or an error that lists them.
    static func choose(
        _ selector: String?, from identities: [KeychainIdentity], kind: SigningIdentityKind, timeZone: TimeZone
    ) throws -> KeychainIdentity {
        guard !identities.isEmpty else {
            throw CLIError("No unexpired \(kind.appleName) identity is in this Mac's keychain. \(kind.whereToGetOne)")
        }
        let matches = KeychainIdentity.matching(selector, in: identities)
        if matches.count == 1 { return matches[0] }
        let list = identities.map { identity in
            "  \(identity.sha1)  \(identity.name)  team \(identity.teamID ?? "?"), until "
                + Format.dateTime(identity.expiresAt, timeZone: timeZone)
        }.joined(separator: "\n")
        let reason = matches.isEmpty && selector != nil
            ? "No identity matches '\(selector!)'."
            : "This keychain has \(identities.count) \(kind.appleName) identities."
        throw CLIError("\(reason) Pick one with --identity <SHA-1, team ID or name>:\n\(list)")
    }
}

/// What the commands say about each kind.
extension SigningIdentityKind {
    /// Apple's name for the certificate.
    fileprivate var appleName: String {
        switch self {
        case .development: "Apple Development"
        case .developerID: "Developer ID Application"
        }
    }

    fileprivate var article: String { self == .development ? "an" : "a" }

    fileprivate var certificate: String { self == .development ? "signing certificate" : "Developer ID certificate" }

    fileprivate var whereToGetOne: String {
        let xcode = "Create one in Xcode › Settings › Accounts › Manage Certificates"
        return switch self {
        case .development: "\(xcode), or run `hangar signing create`."
        case .developerID: "Run this on the Mac that has it. If none does: \(xcode)."
        }
    }

    fileprivate var removeExplanation: String {
        switch self {
        case .development:
            "This deletes Hangar's copy of the certificate; VM archives wait until there is another. It stays valid at Apple: revoke it in the Apple Developer website if you no longer need it."
        case .developerID:
            "This deletes Hangar's copy of the certificate; Developer ID builds then run only on Macs with their own. It is not revoked at Apple, and apps you signed with it keep working."
        }
    }

    private var none: String {
        switch self {
        case .development:
            "No signing certificate: VM archives wait until there is one.\n"
                + "Create one with `hangar signing create`, or import a .p12 with `hangar signing import <file>`."
        case .developerID:
            "No Developer ID certificate: Developer ID builds run only on Macs with their own.\n"
                + "Import yours with `hangar signing developer-id import <file>`, or with --keychain on the Mac that has it."
        }
    }

    /// What to do about the certificate, when there is something to do.
    private func advice(_ status: SigningStatus) -> String? {
        switch (self, status.state) {
        case (.development, _): status.canCreate ? "Renew it with `hangar signing create`." : nil
        case (.developerID, .expiring): "Hangar cannot renew it. Remove this one and import a new one before it expires."
        case (.developerID, .expired): "Developer ID builds run only on Macs with their own. Remove this one and import a new one."
        case (.developerID, _): nil
        }
    }

    fileprivate func render(_ status: SigningStatus, timeZone: TimeZone) -> String {
        guard let identity = status.identity else { return none }
        let state = switch status.state {
        case .active, .none: "active"
        case .expiring: "expiring soon"
        case .expired: "expired"
        }
        var lines = [
            "\(identity.name)",
            "  status:   \(state), until \(Format.dateTime(identity.expiresAt, timeZone: timeZone))",
            "  team:     \(identity.teamID ?? "unknown")",
            "  serial:   \(identity.serialNumber)",
            "  origin:   " + (identity.origin == .created
                ? "created by Hangar \(Format.dateTime(identity.createdAt, timeZone: timeZone))"
                    + (identity.ascCertificateID.map { " (App Store Connect ID \($0))" } ?? "")
                : "imported \(Format.dateTime(identity.createdAt, timeZone: timeZone))"),
        ]
        if let advice = advice(status) { lines.append(advice) }
        return lines.joined(separator: "\n")
    }
}
