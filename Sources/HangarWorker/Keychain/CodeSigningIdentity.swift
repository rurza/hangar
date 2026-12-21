import Foundation
import HangarCore

/// A certificate with its private key, as `security find-identity` lists it.
struct CodeSigningIdentity: Equatable, Sendable {
    /// The certificate's SHA-1.
    var hash: String
    var name: String

    /// Whether it signs for `team`, which a distribution certificate's name ends with; any will do for nil.
    func isFor(team: String?) -> Bool { team.map { name.hasSuffix("(\($0))") } ?? true }

    static func parse(_ output: String) -> [CodeSigningIdentity] {
        output.split(separator: "\n").compactMap { line in
            line.firstMatch(of: /\)\s+([0-9A-Fa-f]{40})\s+"(.+)"/).map { CodeSigningIdentity(hash: String($0.1), name: String($0.2)) }
        }
    }

    /// `-v`: only those macOS accepts right now (not expired or revoked, and issued by a certificate it knows). Name at
    /// least one keychain: with none, `security` looks in all on the search list.
    static func findArguments(in keychains: [String]) -> [String] {
        ["find-identity", "-v", "-p", "codesigning"] + keychains
    }

    /// The valid ones in this Mac's own keychains, in `security`'s order; empty when it fails. What an export has
    /// borrowed from Hangar right now is on the search list too, but is gone when that export ends, so the keychains
    /// are named instead, and nothing is searched when they are not known. `run` runs `security` with the arguments it
    /// gets, nil when it could not.
    static func own(_ run: (_ arguments: [String]) async -> ProcessOutcome?) async -> [CodeSigningIdentity] {
        guard let list = await run(["list-keychains"]), list.exitCode == 0 else { return [] }
        let own = JobKeychain.paths(in: list.output).filter { !ExportKeychainName.matches(path: $0) }
        guard !own.isEmpty, let found = await run(findArguments(in: own)), found.exitCode == 0 else { return [] }
        return parse(found.output)
    }
}
