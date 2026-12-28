import Foundation
import HangarCore

/// Makes a copy of an Xcode bundle pass `codesign`'s full check, and Apple's requirement, before it goes into a VM image.
///
/// Xcode's own build service writes files into the bundle while it builds (27.3 left a `.dia` beside its executable).
/// On the Mac that goes unnoticed, since the Xcode there is approved already. In a new VM, macOS checks the whole seal
/// first, finds a file it does not cover and asks a person, so the first `xcodebuild` waits for ever; removing the file
/// afterwards does not help. So files Apple did not seal leave the copy first. A sealed file that is changed or missing,
/// or another signer, still refuses the bundle.
struct XcodeSignature: Sendable {
    /// Signed by Apple itself (developer.apple.com), or by the Mac App Store.
    static let apple =
        #"(anchor apple and identifier "com.apple.dt.Xcode") or "#
        + #"(anchor apple generic and identifier "com.apple.dt.Xcode" and certificate leaf[field.1.2.840.113635.100.6.1.9])"#
    /// `codesign` names the added files of one nested bundle at a time, so each needs a round (10 seconds to a minute).
    static let maxRounds = 40

    var runner: any ProcessRunner
    var requirement = Self.apple

    /// The arguments of the check: every nested bundle, as strictly as Gatekeeper; one line for each file in the way.
    static func arguments(requirement: String = apple, path: String) -> [String] {
        ["--verify", "--deep", "--strict", "--verbose=1", "-R=" + requirement, path]
    }

    /// Removes from `copy` what its signature does not seal, until the check passes. Returns what went, relative to the
    /// bundle. Throws `VMImageBuildError.notApplesXcode`, naming `original`, when the copy cannot pass.
    func heal(copy: String, of original: String) async throws -> [String] {
        // codesign names files by their real path.
        guard let root = Self.realPath(copy) else { throw VMImageBuildError.xcodeUnreadable(original) }
        // The colour of a Finder tag, which no signature allows on a bundle.
        removexattr(root, "com.apple.FinderInfo", XATTR_NOFOLLOW)
        var leftOut: [String] = []
        for _ in 0..<Self.maxRounds {
            let outcome = try await runner.run(
                ProcessCommand(
                    executable: "/usr/bin/codesign", arguments: Self.arguments(requirement: requirement, path: root),
                    environment: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]),
                onLine: { _ in })
            guard outcome.exitCode != 0 else { return leftOut }
            let finding = Finding(outcome.output)
            var strays = finding.added
            if strays.isEmpty, finding.isLooseInRoot { strays = Self.looseInRoot(of: finding.bundle ?? root) }
            let removed = finding.damaged.isEmpty ? try strays.compactMap { try Self.remove($0, from: root) } : []
            guard !removed.isEmpty else {
                let lines = finding.damaged.isEmpty ? Array(finding.lines.suffix(2)) : Array(finding.damaged.prefix(3))
                let detail = lines.joined(separator: " | ").replacingOccurrences(of: root, with: original)
                throw VMImageBuildError.notApplesXcode(
                    original, detail: detail.isEmpty ? "codesign exited with \(outcome.exitCode)" : detail)
            }
            leftOut += removed
        }
        throw VMImageBuildError.notApplesXcode(original, detail: "still not intact without \(leftOut.count) files Apple did not sign")
    }

    /// Reads the whole bundle (about a minute). Throws `VMImageBuildError.notApplesXcode` when it does not pass.
    func verify(_ path: String) async throws {
        let outcome = try await runner.run(
            ProcessCommand(
                executable: "/usr/bin/codesign", arguments: ["--verify", "--deep", "-R=" + requirement, path],
                environment: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]),
            onLine: { _ in })
        guard outcome.exitCode == 0 else {
            let detail = outcome.output.split(separator: "\n").suffix(2).joined(separator: " | ")
            throw VMImageBuildError.notApplesXcode(path, detail: detail.isEmpty ? "codesign exited with \(outcome.exitCode)" : detail)
        }
    }

    /// What `codesign --verify --deep --strict --verbose=1` says about the first bundle that is not intact.
    private struct Finding {
        var lines: [String]
        var added: [String] = []
        /// "file modified: …", "file missing: …"
        var damaged: [String] = []
        /// The nested bundle it is about; nil for the outer one.
        var bundle: String?

        init(_ output: String) {
            lines = output.split(separator: "\n").map(String.init)
            for line in lines {
                if line.hasPrefix("file added: ") {
                    added.append(String(line.dropFirst("file added: ".count)))
                } else if line.hasPrefix("file modified: ") || line.hasPrefix("file missing: ") {
                    damaged.append(line)
                } else if line.hasPrefix("In subcomponent: ") {
                    bundle = String(line.dropFirst("In subcomponent: ".count))
                }
            }
        }

        /// Files beside `Contents` or `Versions`: codesign says only that there are some.
        var isLooseInRoot: Bool { lines.contains { $0.contains(": unsealed contents present in the ") } }
    }

    /// Everything beside `Contents` in a bundle, or beside `Versions` and the links into it in a framework.
    private static func looseInRoot(of bundle: String) -> [String] {
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: bundle)) ?? []
        let loose: [String]
        if entries.contains("Contents") {
            loose = entries.filter { $0 != "Contents" }
        } else if entries.contains("Versions") {
            loose = entries.filter {
                $0 != "Versions" && (try? FileManager.default.destinationOfSymbolicLink(atPath: bundle + "/" + $0)) == nil
            }
        } else {
            loose = []
        }
        return loose.map { bundle + "/" + $0 }
    }

    /// Removes `path` when it is really inside `root`, however it is spelled. Returns its path relative to `root`, or nil
    /// when it is elsewhere or not there. A symbolic link goes itself, not what it points at.
    private static func remove(_ path: String, from root: String) throws -> String? {
        let name = (path as NSString).lastPathComponent
        guard path.hasPrefix(root + "/"), !["", ".", "..", "/"].contains(name),
            let parent = realPath((path as NSString).deletingLastPathComponent), parent == root || parent.hasPrefix(root + "/")
        else { return nil }
        let file = parent + "/" + name
        var info = stat()
        guard lstat(file, &info) == 0 else { return nil }
        try FileManager.default.removeItem(atPath: file)
        return String(file.dropFirst(root.count + 1))
    }

    static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
