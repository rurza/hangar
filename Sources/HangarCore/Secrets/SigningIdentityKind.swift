import Foundation

/// Which of the two identities Hangar can keep, and which certificates can be it.
public enum SigningIdentityKind: String, Codable, Sendable, CaseIterable {
    /// Apple Development: what a VM archive signs with in its guest.
    case development
    /// Developer ID Application: what a Developer ID export signs with on a Mac that has none of its own.
    case developerID = "developer-id"

    /// How the common names of its certificates start. Older development certificates say "iPhone Developer" or
    /// "Mac Developer". "Developer ID Installer" is another certificate, for packages.
    public var commonNamePrefixes: [String] {
        switch self {
        case .development: ["Apple Development:", "iPhone Developer:", "Mac Developer:"]
        case .developerID: ["Developer ID Application:"]
        }
    }

    /// Whether a certificate with this common name is one of this kind.
    public func includes(commonName: String) -> Bool {
        commonNamePrefixes.contains { commonName.hasPrefix($0) }
    }
}
