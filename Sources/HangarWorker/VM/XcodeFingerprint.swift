import Foundation

/// What tells a finished Xcode on this Mac from one the App Store is replacing: its version and build, and the identity,
/// date and size of the parts an installation touches first and last. Nil while a part is missing. Two equal
/// fingerprints some minutes apart mean nobody is writing the bundle.
public struct XcodeFingerprint: Sendable, Equatable {
    public var xcode: VMSetupXcode
    /// Relative path → inode, modification time and size.
    var parts: [String: [Int64]]

    static let required = ["Contents", "Contents/version.plist"]
    static let landmarks = [
        "", "Contents/Info.plist", "Contents/_CodeSignature", "Contents/MacOS", "Contents/MacOS/Xcode", "Contents/Developer",
        "Contents/Developer/usr/bin", "Contents/Developer/usr/bin/xcodebuild", "Contents/Developer/Platforms",
        "Contents/Developer/Toolchains", "Contents/SharedFrameworks", "Contents/Applications",
    ]
    /// What an Xcode that runs has besides its version: a bundle with its version.plist but without these is still
    /// being copied.
    static let complete = ["Contents/Developer/usr/bin/xcodebuild", "Contents/MacOS/Xcode"]

    public init?(path: String) {
        guard let (version, build) = try? VMImageBuilder.xcodeVersion(at: path) else { return nil }
        xcode = VMSetupXcode(path: path, version: version, build: build)
        parts = [:]
        let platforms = (try? FileManager.default.contentsOfDirectory(atPath: path + "/Contents/Developer/Platforms")) ?? []
        for part in Self.required + Self.landmarks + platforms.map({ "Contents/Developer/Platforms/" + $0 }) {
            var info = stat()
            guard lstat(path + "/" + part, &info) == 0 else {
                if Self.required.contains(part) { return nil }
                continue
            }
            parts[part] = [
                Int64(info.st_ino), Int64(info.st_mtimespec.tv_sec), Int64(info.st_mtimespec.tv_nsec), Int64(info.st_size),
            ]
        }
    }

    /// The parts every working Xcode has are there.
    public var isComplete: Bool { Self.complete.allSatisfy { parts[$0] != nil } }
}
