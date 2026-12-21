import Foundation
import HangarCore
import Hummingbird

extension HangarServerApp {
    /// `POST /api/v1/worker/jobs/{id}/developer-id`: the owner's Developer ID identity, lent to a Mac without its own
    /// for the export it is running. The only response that carries it. It goes to the machine the job is assigned to,
    /// for a Developer ID archive, and only while the export step runs. A job token is refused: a VM's export runs on its
    /// host, and a guest never needs the certificate.
    ///
    /// That does not stop a malicious build on a Mac without VMs. Its scripts run as the worker's user, can read the
    /// machine token, and could report the step and ask here themselves during any Developer ID job on that Mac: they
    /// would have the certificate and its key, not only the use of it. VM builds do not have this exposure; without
    /// them, a Mac should build only repositories its owner trusts.
    ///
    /// It has to be the certificate of the app's team: the one the workflow names, else the one in the optional
    /// `JobDeveloperIDRequest`, which the worker read from the archive.
    ///
    /// `409 developer_id_unavailable` is the one refusal the build's log should show as it is: the server has no
    /// certificate that can sign this app.
    func addDeveloperIDRoute(to worker: RouterGroup<HangarRequestContext>) {
        worker.post("jobs/:id/developer-id") { request, context in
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
            let body = try await request.body.collect(upTo: 4096)
            let archive = body.readableBytes == 0
                ? nil : try JSONCoding.decoder.decode(JobDeveloperIDRequest.self, from: Data(body.readableBytesView))
            let teamID = workflow.teamID ?? archive?.teamID
            guard let identity = try developerID.jobIdentity(teamID: teamID) else {
                throw APIError(
                    code: "developer_id_unavailable",
                    message: developerID.jobProblem(teamID: teamID)
                        ?? "no Developer ID certificate: import one in Settings › Signing")
            }
            context.logger.notice(
                "lent the Developer ID certificate for an export",
                metadata: ["machine": "\(machine.name)", "job": "\(job.id.uuidString)"])
            return try Response.json(identity)
        }
    }
}
