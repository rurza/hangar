import Foundation
import HangarCore

/// Checks that an Xcode bundle is Apple's own and unchanged before it goes into a VM image. A copy in a guest loses its
/// quarantine flag (nobody is there to answer Gatekeeper's question), so this check stands in for Gatekeeper's.
struct XcodeSignature: Sendable {
    /// Signed by Apple itself (developer.apple.com), or by the Mac App Store.
    static let requirement =
        #"(anchor apple and identifier "com.apple.dt.Xcode") or "#
        + #"(anchor apple generic and identifier "com.apple.dt.Xcode" and certificate leaf[field.1.2.840.113635.100.6.1.9])"#

    var runner: any ProcessRunner

    /// Reads the whole bundle (about a minute). Throws `VMImageBuildError.notApplesXcode` when it does not pass.
    func verify(_ path: String) async throws {
        let outcome = try await runner.run(
            ProcessCommand(
                executable: "/usr/bin/codesign", arguments: ["--verify", "--deep", "-R=" + Self.requirement, path],
                environment: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]),
            onLine: { _ in })
        guard outcome.exitCode == 0 else {
            let detail = outcome.output.split(separator: "\n").suffix(2).joined(separator: " | ")
            throw VMImageBuildError.notApplesXcode(path, detail: detail.isEmpty ? "codesign exited with \(outcome.exitCode)" : detail)
        }
    }
}
