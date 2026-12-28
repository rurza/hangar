import Foundation
import HangarCore

extension JobRunner {
    /// What is known to be wrong with an installed Xcode, or nil (`XcodeReadiness.problem`).
    public typealias XcodeCheck = @Sendable (InstalledXcode) async -> XcodeProblem?

    static let xcodeWaits = 20
    static let xcodeWaitInterval: Duration = .seconds(30)

    /// The Xcode a job builds or exports with (`XcodeVersion.pick`). An update may replace it just as the job needs it:
    /// while none is there, or the one the job would get is blocked (`XcodeProblem.blocks`), this waits up to ten
    /// minutes. A first launch that takes longer holds the job up no more. It ends at once when its task is cancelled, so
    /// it runs inside a pipeline step.
    func waitForXcode(requested: String, log: @escaping @Sendable (String) -> Void) async throws -> InstalledXcode {
        var said: String?
        for attempt in 0... {
            var installed = try await locator.installed()
            for index in installed.indices { installed[index].problem = await problem(with: installed[index]) }
            // One that waits for the owner does not keep the job from another that is ready.
            let usable = installed.filter { !$0.isBlocked || $0.problem?.passes == true }
            let best = XcodeVersion.pick(usable, requested: requested)
            if let best, !best.isBlocked || (attempt == Self.xcodeWaits && best.problem?.state == XcodeProblem.preparing) {
                if let problem = best.problem { log("warning: Xcode \(best.version) on \(machineName) \(problem)") }
                return best
            }
            let wanted = best ?? XcodeVersion.pick(installed, requested: requested)
            guard installed.isEmpty || wanted != nil else { throw PreparationError.xcodeNotInstalled(requested) }
            guard attempt < Self.xcodeWaits else {
                if let ready = XcodeVersion.pick(installed.filter { !$0.isBlocked }, requested: requested) { return ready }
                guard let wanted, let problem = wanted.problem else { throw PreparationError.xcodeNotInstalled(requested) }
                throw PreparationError.xcodeNotReady(version: wanted.version, machine: machineName, problem: problem.description)
            }
            let reason = wanted.map { "Xcode \($0.version) \($0.problem?.description ?? "")" } ?? "it is not there right now, perhaps being updated"
            if reason != said { log("waiting for Xcode on \(machineName): \(reason)") }
            said = reason
            try await clock.sleep(for: Self.xcodeWaitInterval)
        }
        throw PreparationError.xcodeNotInstalled(requested)
    }

    private func problem(with xcode: InstalledXcode) async -> XcodeProblem? {
        guard XcodeFingerprint(path: xcode.path)?.isComplete == true else {
            return XcodeProblem(state: XcodeProblem.installing, detail: "is still being installed")
        }
        return await xcodeProblem(xcode)
    }
}
