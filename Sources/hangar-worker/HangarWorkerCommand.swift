import ArgumentParser
import Foundation
import HangarCore
import HangarWorker
import Logging

let defaultSupportDirectory = NSHomeDirectory() + "/Library/Application Support/Hangar/worker"
let defaultConfigPath = defaultSupportDirectory + "/config.json"

@main
struct HangarWorkerCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "hangar-worker", abstract: "The Hangar build worker.",
        subcommands: [Run.self, Doctor.self, Setup.self, Check.self, VMCommand.self, XcodeLicenseCommand.self])

    struct Run: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Runs the worker: heartbeats and builds assigned jobs.")

        @Option(help: "Worker configuration file.")
        var config: String = defaultConfigPath

        func run() async throws {
            LoggingSystem.bootstrap { StreamLogHandler.standardError(label: $0) }
            let logger = Logger(label: "app.hangar.worker")
            WorkerPrivacy.standardUmask()
            let configuration: WorkerConfiguration
            do {
                configuration = try WorkerConfiguration.load(from: config)
            } catch {
                throw ValidationError("\(error)")
            }
            if let warning = WorkerPrivacy.startupWarning(user: NSUserName(), vmBuilds: configuration.vm != nil) {
                logger.warning("\(warning)")
            }
            let runner = LiveProcessRunner()
            let locator = XcodeLocator(runner: runner)
            let readiness = XcodeReadiness(runner: runner, licenseHelper: { XcodeLicenseHelper.state() })
            let connection = HTTPServerConnection(baseURL: configuration.serverURL, token: configuration.token)
            let work = configuration.resolvedWorkDirectory
            var loopConfiguration = configuration
            var vmDoctor: VMDoctor?
            var slotPool: VMSlotPool?
            var imageKeeper: VMImageKeeper?
            let jobRunner: any JobRunning
            if let settings = configuration.vm, VMDataVolume.holds(settings.storage), !(await VMDataVolume.waitForStorage()) {
                logger.error("the encrypted \(VMDataVolume.name) volume is still locked; run `sudo hangar-worker vm setup`, which unlocks it and restarts the worker")
            }
            // Before the leftover job directories go, which hold these keychains: a VM job's is exported under its clone.
            let jobsDirectories = [work + "/jobs", configuration.dataDirectory + "/jobs"]
                + (configuration.vm.map { [VMStorage(root: $0.storage).jobs] } ?? [])
            for line in await ExportKeychain.sweep(jobsDirectories: jobsDirectories, runner: runner) { logger.info("\(line)") }
            if let settings = configuration.vm {
                // VM builds: every job in a fresh VM, as many at once as there are slots.
                let host = VMHost(settings: settings, workDirectory: work, runner: runner)
                for line in VMMaintenance.sweep(storage: host.storage) { logger.info("\(line)") }
                do { try await GuestKeys.ensure(storage: host.storage, runner: runner) } catch {
                    logger.error("could not create the key for VM guests: \(error)")
                }
                let identity = VMIdentityStore(dataDirectory: configuration.dataDirectory)
                var doctor = VMDoctor(host: host, identity: identity)
                let pool = VMSlotPool(count: settings.slots)
                let keeper = VMImageKeeper(host: host, pool: pool, doctor: doctor)
                doctor.imageBuild = { keeper.info }
                // None is free while the running jobs are left to end for Xcode's first launch.
                doctor.heldSlots = { readiness.isReserving ? pool.count : pool.maintenanceCount }
                imageKeeper = keeper
                slotPool = pool
                vmDoctor = doctor
                loopConfiguration.maxConcurrentJobs = settings.slots
                var vmRunner = VMJobRunner(
                    host: host, connection: connection, serverURL: configuration.serverURL, identity: identity, slots: pool,
                    workerBinary: Bundle.main.executablePath ?? CommandLine.arguments[0],
                    readiness: { [doctor] in doctor.readinessProblem() })
                vmRunner.postponeSlotState = { keeper.postponeSlotState() }
                vmRunner.xcodeProblem = { readiness.problem(with: $0) }
                jobRunner = vmRunner
                logger.info("VM builds on", metadata: [
                    "storage": "\(settings.storage)", "slots": "\(settings.slots)",
                    "ready": "\(doctor.readinessProblem() ?? "yes")",
                ])
            } else {
                // Local builds: on this Mac, as this user, signing with the login keychain.
                jobRunner = JobRunner(
                    connection: connection, runner: runner, locator: locator, dataDirectory: work,
                    jobTimeout: configuration.jobTimeout, xcodeProblem: { readiness.problem(with: $0) })
            }
            // Removes what Hangar no longer needs on this Mac, and measures what it uses for the heartbeat.
            let sweeper = DiskSweeper(
                locations: DiskSweeper.Locations(
                    workDirectory: work, dataDirectory: configuration.dataDirectory, vm: configuration.vm),
                pool: slotPool, hostXcodes: { try? await locator.installed() })
            let loop = WorkerLoop(
                configuration: loopConfiguration, connection: connection,
                doctor: HangarWorker.Doctor(
                    runner: runner, locator: locator, dataDirectory: work, vm: vmDoctor, readiness: readiness,
                    licenseHelper: { XcodeLicenseHelper.state() },
                    diskUsage: { sweeper.usage }),
                jobRunner: jobRunner, sweeper: sweeper, keychain: LoginKeychainIdentities(),
                imageKeeper: imageKeeper)
            logger.info("worker started", metadata: [
                "server": "\(configuration.serverURL)", "version": "\(JobRunner.workerVersion)", "work": "\(work)",
                "builds": "\(configuration.vm == nil ? "local" : "vm")",
            ])
            let signals = Self.stopOnSignals(loop)
            await loop.run()
            signals.forEach { $0.cancel() }
            logger.info("worker stopped")
        }

        /// SIGTERM (launchd stopping the agent, `launchctl bootout`, an update) and SIGINT stop the worker
        /// gracefully: running jobs are cancelled with the reason, report it and clean up before the process exits.
        /// launchd sends SIGKILL if that takes longer than the plist's `ExitTimeOut` (120 s; launchd's default is 20 s).
        static func stopOnSignals(_ loop: WorkerLoop) -> [any DispatchSourceSignal] {
            [(SIGTERM, "SIGTERM"), (SIGINT, "SIGINT")].map { number, name in
                signal(number, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
                source.setEventHandler {
                    Task { await loop.stop(reason: "hangar-worker on \(JobRunner.computerName) was stopped (\(name))") }
                }
                source.resume()
                return source
            }
        }
    }

    struct Doctor: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Prints this machine's health report as JSON.")

        @Option(help: "Worker configuration file; with VM builds on, the report has a vm section.")
        var config: String = defaultConfigPath

        func run() async throws {
            let runner = LiveProcessRunner()
            let configuration = try? WorkerConfiguration.load(from: config)
            let vm = configuration?.vm.map { settings in
                VMDoctor(
                    host: VMHost(settings: settings, runner: runner),
                    identity: VMIdentityStore(dataDirectory: configuration!.dataDirectory))
            }
            // Only looks: a first launch is the worker's loop's to start. Unlike a heartbeat, this waits for the answers.
            let locator = XcodeLocator(runner: runner)
            let readiness = XcodeReadiness(runner: runner, licenseHelper: { XcodeLicenseHelper.state() })
            _ = readiness.checked((try? await locator.installed()) ?? [])
            await readiness.settle()
            let doctor = HangarWorker.Doctor(runner: runner, locator: locator, vm: vm, readiness: readiness, licenseHelper: { XcodeLicenseHelper.state() })
            let encoder = JSONCoding.encoder
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(await doctor.report(runningJobIDs: []))
            print(String(decoding: data, as: UTF8.self))
        }
    }

    struct Check: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Checks that the server still accepts this machine's token.",
            discussion: """
                Prints the machine's name on standard output and a message on standard error. Exit status: 0 the \
                token is accepted, 3 the server refuses it (the machine was removed in Hangar), 4 the server cannot \
                be reached, 2 the configuration cannot be read, 1 anything else. Nothing secret is printed.
                """)

        @Option(help: "Worker configuration file.")
        var config: String = defaultConfigPath

        func run() async throws {
            let configuration: WorkerConfiguration
            do {
                configuration = try WorkerConfiguration.load(from: config)
            } catch {
                FileHandle.standardError.write(Data("\(error)\n".utf8))
                throw ExitCode(2)
            }
            let outcome = await WorkerCheck.run(configuration: configuration, transport: URLSessionTransport())
            FileHandle.standardError.write(Data((outcome.message(server: configuration.serverURL) + "\n").utf8))
            if case .accepted(let machine) = outcome { print(machine.name) }
            if outcome.exitCode != 0 { throw ExitCode(outcome.exitCode) }
        }
    }

    struct Setup: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Writes the worker configuration (mode 0600).",
            discussion: "The token may come from HANGAR_WORKER_TOKEN instead of --token, which keeps it out of the process list.")

        @Option(help: "The Hangar server's URL, such as http://mac-mini:8787.")
        var server: String
        @Option(help: "The machine's token from `hangar machines add`. Default: $HANGAR_WORKER_TOKEN.")
        var token: String?
        @Option(help: "Where the worker keeps its state.")
        var dataDir: String = defaultSupportDirectory
        @Option(help: "Where checkouts, DerivedData and job files go; no spaces. Default: the data directory when its path has no spaces, else ~/.hangar/<name>.")
        var workDir: String?
        @Option(help: "Jobs to run at once on the host. Default: the existing configuration's, else 1.")
        var maxJobs: Int?
        @Option(help: "Configuration file to write.")
        var config: String = defaultConfigPath

        func run() async throws {
            guard let url = URL(string: server), let scheme = url.scheme, ["http", "https"].contains(scheme),
                url.host != nil
            else { throw ValidationError("--server must be an http(s) URL") }
            guard let token = token ?? ProcessInfo.processInfo.environment["HANGAR_WORKER_TOKEN"], !token.isEmpty else {
                throw ValidationError("pass --token or set HANGAR_WORKER_TOKEN")
            }
            guard (maxJobs ?? 1) >= 1 else { throw ValidationError("--max-jobs must be at least 1") }
            if let workDir, workDir.contains(where: \.isWhitespace) {
                throw ValidationError("--work-dir must not contain spaces: scripts written for Xcode Cloud assume none")
            }
            // An existing configuration keeps its work directory, job limit and VM builds unless replaced.
            let existing = try? WorkerConfiguration.load(from: config)
            try WorkerConfiguration.setup(
                serverURL: url, token: token, maxConcurrentJobs: maxJobs, dataDirectory: dataDir,
                workDirectory: workDir, existing: existing
            ).write(to: config)
            print("Wrote \(config)")
        }
    }
}
