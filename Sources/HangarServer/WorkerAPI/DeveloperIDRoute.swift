import Foundation
import HangarCore
import Hummingbird

extension HangarServerApp {
    /// `POST /api/v1/worker/jobs/{id}/developer-id`: the owner's Developer ID identity, lent to a Mac without its own
    /// for the export it is running. The only response that carries it. It goes to the machine the job is assigned to,
    /// for a Developer ID archive, and only while the export step runs, so not while the repository's own scripts do.
    /// A job token is refused: a VM's export runs on its host, and a guest never needs the certificate.
    ///
    /// `409 developer_id_unavailable` is the one refusal the build's log should show as it is: the server has no
    /// certificate that can sign this app.
    func addDeveloperIDRoute(to worker: RouterGroup<HangarRequestContext>) {
        worker.post("jobs/:id/developer-id") { _, context in
            try context.requireMachineToken()
            let machine = try context.requireMachine()
            let job = try running(workerJob(context))
            guard job.action.kind == .archive, job.action.export == .developerID else {
                throw APIError(
                    code: "not_a_developer_id_archive", message: "Only a Developer ID archive gets the Developer ID certificate.")
            }
            guard job.steps.contains(where: { $0.name == StepName.export && $0.status == .running }) else {
                throw APIError(code: "job_state_conflict", message: "Job \(job.id.uuidString) is not exporting.")
            }
            guard let workflow = try builds.workflow(buildID: job.buildID) else { throw IncompleteJob(jobID: job.id) }
            guard let identity = try developerID.jobIdentity(teamID: workflow.teamID) else {
                throw APIError(
                    code: "developer_id_unavailable",
                    message: developerID.jobProblem(teamID: workflow.teamID)
                        ?? "no Developer ID certificate: import one in Settings › Signing")
            }
            context.logger.notice(
                "lent the Developer ID certificate for an export",
                metadata: ["machine": "\(machine.name)", "job": "\(job.id.uuidString)"])
            return try Response.json(identity)
        }
    }
}
