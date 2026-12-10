import Foundation
import HangarCore

/// The bundle IDs an archive signs, so a VM guest can ask Hangar for exactly those development profiles.
///
/// Xcode names only a scheme's direct targets (`-showBuildSettings … -scheme … archive` leaves out their
/// dependencies), so the targets come from the scheme file and the project files, and Xcode only resolves each
/// target's settings: one `-showBuildSettings` call per project, for the scheme's archive configuration, with the
/// archive's environment, no `-sdk` (each target keeps its own) and no `-xcconfig`.
enum ArchiveBundleIDs {
    /// Product types whose bundle gets signed with a profile of its own.
    static let signedProductTypes: Set<String> = Set(
        [
            "application", "application.on-demand-install-capable", "application.watchapp",
            "application.watchapp2", "application.watchapp2-container", "application.messages", "app-extension",
            "app-extension.messages", "app-extension.messages-sticker-pack", "app-extension.intents-service",
            "extensionkit-extension", "watchkit-extension", "watchkit2-extension", "tv-app-extension", "xpc-service",
            "system-extension", "driver-extension",
        ].map { "com.apple.product-type." + $0 })

    /// A listed type, or any other kind of application or app extension.
    static func isSigned(productType: String) -> Bool {
        signedProductTypes.contains(productType)
            || productType.hasPrefix("com.apple.product-type.application")
            || productType.hasPrefix("com.apple.product-type.app-extension")
    }

    struct TooManyBundleIDs: Error, Equatable, CustomStringConvertible {
        var count: Int
        var description: String {
            "this archive signs \(count) bundle IDs; Hangar provides development profiles for at most "
                + "\(JobProvisioningRequest.maximumBundleIDs)"
        }
    }

    /// Why the list could not be made; the archive then asks for the app's bundle IDs by name.
    struct ListingFailure: Error, Equatable, CustomStringConvertible {
        var reason: String
        var description: String { reason }
    }

    /// One target's entry in `-showBuildSettings -json`.
    typealias TargetSettings = (target: String, productType: String, bundleID: String)

    static func settingsCommand(
        project: String, targets: [String], configuration: String, developerDir: String,
        environment: [String: String]
    ) -> ProcessCommand {
        let arguments =
            ["-showBuildSettings", "-json", "-project", project]
            + targets.flatMap { ["-target", $0] }
            + ["-configuration", configuration, "-disableAutomaticPackageResolution"]
        var environment = environment
        environment["DEVELOPER_DIR"] = developerDir
        // Standard error carries warnings that would break the JSON.
        return ProcessCommand(
            executable: "/usr/bin/xcodebuild", arguments: arguments, environment: environment,
            discardsStandardError: true)
    }

    /// Each entry's target, `PRODUCT_TYPE` and `PRODUCT_BUNDLE_IDENTIFIER`; an entry without both (an aggregate
    /// target) is left out. Nil when the output is not `-showBuildSettings -json`'s.
    static func parseSettings(_ json: Data) -> [TargetSettings]? {
        guard let entries = try? JSONSerialization.jsonObject(with: json) as? [[String: Any]] else { return nil }
        return entries.compactMap { entry in
            guard let target = entry["target"] as? String, let settings = entry["buildSettings"] as? [String: Any],
                let productType = settings["PRODUCT_TYPE"] as? String,
                let bundleID = settings["PRODUCT_BUNDLE_IDENTIFIER"] as? String
            else { return nil }
            return (target, productType, bundleID)
        }
    }

    /// The bundle IDs of signed products that are valid IDs (an unresolved `$(…)` is not), each once, sorted.
    static func signedBundleIDs(_ settings: [TargetSettings]) -> [String] {
        Set(
            settings.filter {
                isSigned(productType: $0.productType) && JobProvisioningRequest.isValidBundleID($0.bundleID)
            }.map(\.bundleID)
        ).sorted()
    }

    /// The bundle IDs the archive of `action` signs: the scheme's archive targets and everything they depend on, as
    /// Xcode resolves them. `.failure` when they cannot be listed (xcodebuild failing to start included); throws
    /// only `TooManyBundleIDs` when there are more than Hangar provides profiles for, and `CancellationError`.
    static func list(
        workflow: Workflow, action: WorkflowAction, repository: String, developerDir: String,
        environment: [String: String], runner: any ProcessRunner
    ) async throws -> Result<[String], ListingFailure> {
        var skipped: [String] = []
        return try await list(
            workflow: workflow, action: action, repository: repository, developerDir: developerDir,
            environment: environment, runner: runner, skipped: &skipped)
    }

    /// `list`, naming each dependency left out because it could not be followed in `skipped` ("<target>: <why>").
    static func list(
        workflow: Workflow, action: WorkflowAction, repository: String, developerDir: String,
        environment: [String: String], runner: any ProcessRunner, skipped: inout [String]
    ) async throws -> Result<[String], ListingFailure> {
        guard workflow.project != nil || workflow.workspace != nil else {
            return .failure(ListingFailure(reason: "the workflow names no project or workspace"))
        }
        let targets: [TargetReference]
        let configuration: String
        do {
            guard let scheme = try XcodeScheme.find(named: action.scheme, workflow: workflow, repository: repository)
            else { return .failure(ListingFailure(reason: "the scheme \(action.scheme) has no scheme file")) }
            configuration = scheme.archiveConfiguration
            targets = try ProjectGraph.closure(of: scheme.targets, repository: repository, skipped: &skipped)
        } catch let error as ProjectGraph.Unreadable {
            return .failure(ListingFailure(reason: error.description))
        } catch {
            let reason = "could not read the scheme \(action.scheme): \(error.localizedDescription)"
            return .failure(ListingFailure(reason: reason))
        }

        var projects: [String] = []
        var targetsByProject: [String: [String]] = [:]
        for target in targets {
            if targetsByProject[target.project] == nil { projects.append(target.project) }
            targetsByProject[target.project, default: []].append(target.name)
        }
        var settings: [TargetSettings] = []
        for project in projects {
            let names = targetsByProject[project] ?? []
            switch try await self.settings(
                project: project, targets: names, configuration: configuration, developerDir: developerDir,
                environment: environment, runner: runner)
            {
            case .success(let found):
                // Only the targets asked about count.
                settings += found.filter { names.contains($0.target) }
            case .failure(let failure):
                return .failure(failure)
            }
        }

        let bundleIDs = signedBundleIDs(settings)
        guard !bundleIDs.isEmpty else { return .failure(ListingFailure(reason: "Xcode listed no signed bundle")) }
        guard bundleIDs.count <= JobProvisioningRequest.maximumBundleIDs else {
            throw TooManyBundleIDs(count: bundleIDs.count)
        }
        return .success(bundleIDs)
    }

    /// One call for all of a project's targets; if it fails, one call per target, all of which must work.
    private static func settings(
        project: String, targets: [String], configuration: String, developerDir: String,
        environment: [String: String], runner: any ProcessRunner
    ) async throws -> Result<[TargetSettings], ListingFailure> {
        func run(_ targets: [String]) async throws -> Result<[TargetSettings], ListingFailure> {
            let command = settingsCommand(
                project: project, targets: targets, configuration: configuration, developerDir: developerDir,
                environment: environment)
            // The JSON stays out of the job's log.
            let outcome: ProcessOutcome
            do {
                outcome = try await runner.run(command, onLine: { _ in })
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // xcodebuild could not be started: the archive asks by name instead.
                let reason = "could not run xcodebuild -showBuildSettings: \(error.localizedDescription)"
                return .failure(ListingFailure(reason: reason))
            }
            guard outcome.exitCode == 0 else {
                return .failure(
                    ListingFailure(reason: "xcodebuild -showBuildSettings exited with status \(outcome.exitCode)"))
            }
            guard let parsed = parseSettings(Data(outcome.output.utf8)) else {
                return .failure(ListingFailure(reason: "xcodebuild -showBuildSettings printed no settings"))
            }
            return .success(parsed)
        }

        let together = try await run(targets)
        guard case .failure = together, targets.count > 1 else { return together }
        var settings: [TargetSettings] = []
        for target in targets {
            switch try await run([target]) {
            case .success(let found): settings += found
            case .failure(let failure): return .failure(failure)
            }
        }
        return .success(settings)
    }
}
