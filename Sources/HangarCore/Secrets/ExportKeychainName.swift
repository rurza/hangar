import Foundation

/// The file name of the keychain that holds Hangar's Developer ID certificate on a Mac for one export. The user's
/// search list names it meanwhile, so this is how everything else tells it from the Mac's own keychains: what is in
/// it must not count as this Mac's, and one left by a worker that was killed is removed.
public enum ExportKeychainName {
    private static let prefix = "hangar-export-"
    private static let suffix = ".keychain-db"

    public static func make(jobID: UUID) -> String { prefix + jobID.uuidString + suffix }

    /// Whether the keychain at `path` is one of these.
    public static func matches(path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        return name.hasPrefix(prefix) && name.hasSuffix(suffix)
    }
}
