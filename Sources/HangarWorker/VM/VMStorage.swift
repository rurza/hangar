import Foundation
import HangarCore

/// The VM storage directory (VM builds design, *Image storage*), all on one APFS volume:
///
/// ```
/// keys/                       id_ed25519, id_ed25519.pub: the host's key into every guest
/// images/<name>/              config.json disk.img nvram.bin (Tart's layout), image.json, known_hosts
/// images/<name>/slots/<n>/    disk.img nvram.bin (clones), state.vzstate, slot.json
/// images/.partial-<name>/     an import or image build in progress, renamed to <name> when complete
/// jobs/<job-id>/              disk.img nvram.bin (clones), share/; deleted when the job ends
/// ```
///
/// Everything is private to the worker's user (0700 directories): a running job's clone holds its secrets.
public struct VMStorage: Sendable, Equatable {
    public var root: String

    public init(root: String) {
        self.root = URL(fileURLWithPath: root).standardizedFileURL.path
    }

    public var keys: String { root + "/keys" }
    public var privateKey: String { keys + "/id_ed25519" }
    public var publicKey: String { privateKey + ".pub" }
    public var images: String { root + "/images" }
    public var jobs: String { root + "/jobs" }

    public func image(_ name: String) -> VMImageDirectory { VMImageDirectory(path: images + "/" + name, name: name) }
    /// Where an import or a build of `name` is assembled.
    public func partialImage(_ name: String) -> VMImageDirectory {
        VMImageDirectory(path: images + "/" + Self.partialPrefix + name, name: name)
    }
    public func job(_ id: UUID) -> VMJobDirectory { VMJobDirectory(path: jobs + "/" + id.uuidString) }

    static let partialPrefix = ".partial-"

    /// Image names are directory names: letters, digits, `.`, `-` and `_`, not starting with a dot.
    public static func isValidImageName(_ name: String) -> Bool {
        guard let first = name.first, first != ".", name.count <= 64 else { return false }
        return name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
    }

    /// Creates the root, `keys`, `images` and `jobs` at mode 0700.
    public func create() throws {
        for directory in [root, keys, images, jobs] {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            try WorkerPrivacy.setMode(0o700, at: directory)
        }
    }

    /// The complete images, by name; partial ones are skipped.
    public func imageNames() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: images)) ?? []
        return names.filter { !$0.hasPrefix(".") && FileManager.default.fileExists(atPath: images + "/" + $0 + "/" + VMImageDirectory.metadataName) }
            .sorted()
    }

    /// Deletes every job clone: no VM outlives the process that ran it (`kill -9` of the owner ends its VM), so
    /// whatever is in `jobs/` at start-up is a leftover. Returns the names removed.
    @discardableResult
    public func sweepJobs() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: jobs)) ?? []
        var removed: [String] = []
        for name in names.sorted() {
            if (try? SafeRemoval.removeItem(atPath: jobs + "/" + name, within: jobs)) != nil { removed.append(name) }
        }
        return removed
    }

    /// What an interrupted `VZMacOSInstaller` leaves in the temporary directory (the spike found 1 GiB there).
    @discardableResult
    public static func sweepInstallerLeftovers(temporaryDirectory: String = NSTemporaryDirectory()) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: temporaryDirectory)) ?? []
        var removed: [String] = []
        for name in names where name.hasPrefix("com.apple.Virtualization.Installation.") {
            if (try? FileManager.default.removeItem(atPath: (temporaryDirectory as NSString).appendingPathComponent(name))) != nil {
                removed.append(name)
            }
        }
        return removed
    }
}

/// Held by an import or a build for as long as it assembles `images/.partial-<name>`: an flock on the partial's
/// `.lock`, which the process holds until it ends however it ends, so the disk sweep can tell a partial still being
/// assembled (perhaps by `vm image build` in another process) from one an interrupted run left behind.
public final class VMPartialLock: @unchecked Sendable {
    static let fileName = ".lock"

    private var descriptor: Int32
    private let path: String

    /// Locks `partial` (the directory must exist). Throws when another process holds it.
    public init(_ partial: String) throws {
        path = partial + "/" + Self.fileName
        descriptor = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw VMStorageError.unreadable(path) }
        // Tried for a moment: `isHeld`, asked by a job or a heartbeat, takes the lock for an instant to look.
        var tries = 0
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            tries += 1
            guard tries < 5 else {
                close(descriptor)
                throw VMStorageError.unreadable(path)
            }
            usleep(20_000)
        }
    }

    /// Removes the lock file before the partial is renamed into a complete image; the lock is held until `release`.
    public func removeFile() { unlink(path) }

    public func release() {
        guard descriptor >= 0 else { return }
        close(descriptor)
        descriptor = -1
    }

    deinit { release() }

    /// The names of the images being assembled right now, by this process or another.
    public static func heldPartials(in storage: VMStorage) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: storage.images)) ?? []
        return names.filter { $0.hasPrefix(VMStorage.partialPrefix) && isHeld(storage.images + "/" + $0) }
            .map { String($0.dropFirst(VMStorage.partialPrefix.count)) }.sorted()
    }

    static func isHeld(_ partial: String) -> Bool {
        let descriptor = open(partial + "/" + fileName, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        return flock(descriptor, LOCK_SH | LOCK_NB) != 0
    }

    /// A partial whose lock no process holds; one without a lock file (from an older worker, or the instant before
    /// its rename) once nothing in it has changed for a day.
    public static func isAbandoned(_ partial: String, now: Date) -> Bool {
        if FileManager.default.fileExists(atPath: partial + "/" + fileName) { return !isHeld(partial) }
        guard let modified = DiskSweepPlan.lastModified(tree: partial) else { return false }
        return now.timeIntervalSince(modified) > DiskSweepPlan.temporaryMaxAge
    }
}

/// One image: Tart's `config.json`, `disk.img` and `nvram.bin`, plus Hangar's `image.json`.
public struct VMImageDirectory: Sendable, Equatable {
    public var path: String
    public var name: String

    static let metadataName = "image.json"

    public var config: String { path + "/config.json" }
    public var disk: String { path + "/disk.img" }
    public var nvram: String { path + "/nvram.bin" }
    public var metadata: String { path + "/" + Self.metadataName }
    /// The guest's SSH host keys, recorded when the image was built: every clone has the same ones.
    public var knownHosts: String { path + "/known_hosts" }
    public var slots: String { path + "/slots" }
    public func slot(_ index: Int) -> VMSlotDirectory { VMSlotDirectory(path: slots + "/\(index)", index: index) }
}

/// A slot of an image: its own disk and NVRAM clones and the state saved from them.
public struct VMSlotDirectory: Sendable, Equatable {
    public var path: String
    public var index: Int

    public var disk: String { path + "/disk.img" }
    public var nvram: String { path + "/nvram.bin" }
    public var state: String { path + "/state.vzstate" }
    public var metadata: String { path + "/slot.json" }
    /// The empty directory the slot's share device pointed at when its state was saved.
    public var share: String { path + "/share" }
}

/// A job's clone; the whole directory goes when the job ends.
public struct VMJobDirectory: Sendable, Equatable {
    public var path: String

    public var disk: String { path + "/disk.img" }
    public var nvram: String { path + "/nvram.bin" }
    /// Mounted read-only in the guest (tag `hangar`). Never holds a secret.
    public var share: String { path + "/share" }
}

public enum VMStorageError: Error, Equatable, CustomStringConvertible {
    case notAPFS(path: String, type: String)
    case ownershipIgnored(path: String)
    case cloneFailed(from: String, to: String, errno: Int32)
    case unreadable(String)
    /// The encrypted VM volume is not mounted: still locked, or gone.
    case volumeLocked

    public var description: String {
        switch self {
        case .notAPFS(let path, let type):
            "\(path) is on a \(type) volume; VM storage must be on APFS, where disks clone in an instant"
        case .ownershipIgnored(let path):
            "the volume of \(path) ignores ownership, so every local user could read a running job's clone; run `sudo diskutil enableOwnership <volume>`"
        case .cloneFailed(let from, let to, let code):
            code == EXDEV
                ? "cannot clone \(from) to \(to): they are on different volumes"
                : "cannot clone \(from) to \(to): \(String(cString: strerror(code)))"
        case .unreadable(let path): "cannot read \(path)"
        case .volumeLocked:
            "the encrypted \(VMDataVolume.name) volume is not mounted (\(VMDataVolume.daemonLabel) unlocks it at every boot)"
        }
    }
}

/// Volume facts and APFS clones.
public enum VMVolume {
    /// An APFS clone: instant, and it shares blocks until either copy changes. Fails across volumes.
    public static func clone(_ source: String, to destination: String) throws {
        guard clonefile(source, destination, 0) == 0 else {
            throw VMStorageError.cloneFailed(from: source, to: destination, errno: errno)
        }
    }

    /// The file system type ("apfs", "hfs", "exfat") of the volume holding `path`, or of its nearest existing parent.
    public static func fileSystemType(of path: String) -> String? {
        volumeInfo(of: path).map { info in
            withUnsafeBytes(of: info.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
    }

    /// False on a volume mounted with "Ignore ownership" (external drives by default).
    public static func ownershipEnabled(at path: String) -> Bool {
        guard let info = volumeInfo(of: path) else { return false }
        return info.f_flags & UInt32(MNT_IGNORE_OWNERSHIP) == 0
    }

    /// Whether files clone between the two, which must exist.
    public static func areOnOneVolume(_ a: String, _ b: String) -> Bool {
        var first = stat(), second = stat()
        return stat(a, &first) == 0 && stat(b, &second) == 0 && first.st_dev == second.st_dev
    }

    /// The mount point of the volume holding `path` ("/Volumes/SSD"), or nil.
    public static func mountPoint(of path: String) -> String? {
        volumeInfo(of: path).map { info in
            withUnsafeBytes(of: info.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
    }

    /// Free space as System Settings counts it: purgeable space too (local snapshots, which hold the blocks of every
    /// deleted job clone for a day), since macOS frees it when a write needs it. "Important usage" can read 0 outside
    /// a login session; the plain `statfs` count stands in for it then.
    public static func freeGB(at path: String) -> Double {
        guard let info = volumeInfo(of: path), let mount = mountPoint(of: path) else { return 0 }
        let important = (try? URL(fileURLWithPath: mount).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage ?? 0
        if important > 0 { return Double(important) / 1_000_000_000 }
        return Double(info.f_bavail) * Double(info.f_bsize) / 1_000_000_000
    }

    /// Nil when `path` can hold VM storage, else why not.
    public static func problem(at path: String) -> VMStorageError? {
        if VMDataVolume.holds(path), !FileManager.default.fileExists(atPath: path) { return .volumeLocked }
        guard let type = fileSystemType(of: path) else { return .unreadable(path) }
        guard type == "apfs" else { return .notAPFS(path: path, type: type) }
        guard ownershipEnabled(at: path) else { return .ownershipIgnored(path: path) }
        return nil
    }

    private static func volumeInfo(of path: String) -> Darwin.statfs? {
        var candidate = URL(fileURLWithPath: path).standardizedFileURL.path
        while true {
            var info = Darwin.statfs()
            if statfs(candidate, &info) == 0 { return info }
            guard candidate != "/" else { return nil }
            candidate = (candidate as NSString).deletingLastPathComponent
        }
    }
}
