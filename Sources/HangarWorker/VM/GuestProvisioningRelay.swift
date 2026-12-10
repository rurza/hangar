import Foundation
import HangarCore
import Logging
import Synchronization

/// The host's side of the guest's mid-job request for development profiles: it relays the first `hangar-provisioning`
/// line of a job to `POST /worker/jobs/{id}/provisioning` with the machine's token, and writes the answer to the
/// guest's standard input. The answer can hold the development key, so it goes out as `SensitiveText` and is never
/// logged. A job asks once: a later request is ignored.
final class GuestProvisioningRelay: Sendable {
    private struct State {
        var asked = false
        var session: (any GuestSession)?
        /// A reply ready before the session was attached.
        var pending: SensitiveText?
        var task: Task<Void, Never>?
        var cancelled = false
    }

    private let jobID: UUID
    private let isArchive: Bool
    private let useServerIdentity: Bool
    private let connection: any ServerConnection & JobTokenIssuing
    private let logger: Logger
    private let state = Mutex(State())

    init(
        jobID: UUID, isArchive: Bool, useServerIdentity: Bool, connection: any ServerConnection & JobTokenIssuing,
        logger: Logger
    ) {
        self.jobID = jobID
        self.isArchive = isArchive
        self.useServerIdentity = useServerIdentity
        self.connection = connection
        self.logger = logger
    }

    /// The session replies go to; a reply that is already waiting goes out now.
    func attach(_ session: any GuestSession) {
        let pending = state.withLock { state -> SensitiveText? in
            state.session = session
            defer { state.pending = nil }
            return state.pending
        }
        if let pending { session.send(pending) }
    }

    /// The guest asked for its archive's development profiles.
    func handle(_ request: GuestProvisioningRequest) {
        let metadata: Logger.Metadata = ["job": "\(jobID)"]
        enum Turn { case first, again, cancelled }
        let turn = state.withLock { state -> Turn in
            if state.cancelled { return .cancelled }
            if state.asked { return .again }
            state.asked = true
            return .first
        }
        switch turn {
        case .first: break
        case .again:
            logger.warning("ignored a second request for development profiles from the build VM", metadata: metadata)
            return
        case .cancelled:
            // The session has ended; nobody waits for an answer.
            return
        }
        guard isArchive else {
            reply(GuestControl.provisioningFailed("only an archive gets development profiles"))
            return
        }
        let listed = request.bundleIDs.map { "\($0.count) bundle IDs" } ?? "the app's bundle IDs by name"
        logger.info("the build VM asks for development profiles (\(request.platform.rawValue), \(listed))", metadata: metadata)
        let task = Task { [jobID, connection, useServerIdentity] in
            let control: GuestControl
            do {
                let answer = try await connection.provisioning(
                    jobID: jobID, JobProvisioningRequest(useServerIdentity: useServerIdentity, bundleIDs: request.bundleIDs))
                control = .provisioning(answer)
            } catch {
                control = .provisioningFailed("could not ask Hangar for this archive's development profiles: \(error)")
            }
            guard !Task.isCancelled else { return }
            self.reply(control)
        }
        state.withLock { $0.task = task }
    }

    /// The session ended: an answer still on its way is dropped.
    func cancel() {
        let task = state.withLock { state -> Task<Void, Never>? in
            state.cancelled = true
            state.session = nil
            state.pending = nil
            return state.task
        }
        task?.cancel()
    }

    private func reply(_ control: GuestControl) {
        let line = SensitiveText(control.line)
        let session = state.withLock { state -> (any GuestSession)? in
            guard !state.cancelled else { return nil }
            if state.session == nil { state.pending = line }
            return state.session
        }
        session?.send(line)
    }
}
