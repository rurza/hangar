import Foundation
import HangarCore

/// The copy of this Mac's Xcode that goes into a VM image: healed and verified (`XcodeSignature`), and out of reach of
/// builds, which write into the Xcode they run and may do so while it is copied into the VM. The Mac's own Xcode is only
/// read. The copy is an APFS clone, so it takes about 40 seconds and next to no space.
///
/// ```
/// <work directory>/.xcode-copies/<image name>/    .lock, Xcode.app
/// images/.partial-<name>/xcode/                   the same, when the Xcode is not on the work directory's volume
/// ```
///
/// Clones stay on one volume, and VM storage is usually a volume of its own; the work directory is on the one with
/// `/Applications`. Deleted once the VM has the bundle. What a killed build leaves is swept (`VMPartialLock`).
public final class XcodeCopy: Sendable {
    /// Hidden, so Spotlight and Xcode's own tools do not find a second Xcode there.
    static let directoryName = ".xcode-copies"
    /// Room for an Xcode copied in full, its files no longer compressed.
    static let fullCopyGB = 15

    let directory: String
    var path: String { directory + "/Xcode.app" }
    private let lock: VMPartialLock

    private init(directory: String, lock: VMPartialLock) {
        self.directory = directory
        self.lock = lock
    }

    public static func directory(for image: String, workDirectory: String) -> String {
        workDirectory + "/" + directoryName + "/" + image
    }

    /// Clones `source`, a complete Xcode of `original`'s state, for the image assembled in `partial`.
    static func make(
        of source: String, original: XcodeFingerprint, for partial: VMImageDirectory, host: VMHost
    ) async throws -> XcodeCopy {
        // `/Applications/Xcode.app` may be a link to `Xcode-27.3.app`.
        guard let bundle = XcodeSignature.realPath(source) else { throw VMImageBuildError.xcodeUnreadable(source) }
        var directory = partial.path + "/xcode"
        if let work = host.workDirectory {
            try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
            if VMVolume.areOnOneVolume(work, bundle) { directory = Self.directory(for: partial.name, workDirectory: work) }
        }
        if directory.hasPrefix(partial.path), !VMVolume.areOnOneVolume(partial.path, bundle) {
            let free = Int(VMVolume.freeGB(at: partial.path))
            guard free >= host.settings.floorGB + fullCopyGB else {
                throw VMError.failed(
                    "only \(free) GB free for VMs, and a copy of \(source), which is on another volume, needs \(fullCopyGB) GB above the floor of \(host.settings.floorGB) GB")
            }
        }
        try FileManager.default.createDirectory(
            atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lock: VMPartialLock
        do { lock = try VMPartialLock(directory) } catch { throw VMImageBuildError.beingBuilt(partial.name) }
        let copy = XcodeCopy(directory: directory, lock: lock)
        do {
            // An interrupted build's.
            if FileManager.default.fileExists(atPath: copy.path) { try FileManager.default.removeItem(atPath: copy.path) }
            // -c clones, and copies in full where it cannot; -p keeps the attributes, which hold signatures.
            let outcome = try await host.runner.run(
                ProcessCommand(
                    executable: "/bin/cp", arguments: ["-cRp", bundle, copy.path], environment: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]),
                onLine: { _ in })
            // cp fails on files that go away under it: say why.
            guard XcodeFingerprint(path: source) == original else { throw VMImageBuildError.xcodeChanged(source) }
            guard outcome.exitCode == 0 else {
                let detail = outcome.output.split(separator: "\n").suffix(2).joined(separator: " | ")
                throw VMError.failed("could not copy \(source): \(detail.isEmpty ? "cp exited with \(outcome.exitCode)" : detail)")
            }
            return copy
        } catch {
            copy.remove()
            throw error
        }
    }

    /// Deletes the copy; again does nothing.
    func remove() {
        guard FileManager.default.fileExists(atPath: directory) else { return }
        try? FileManager.default.removeItem(atPath: directory)
        lock.release()
    }
}
