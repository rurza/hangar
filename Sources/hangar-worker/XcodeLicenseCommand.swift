import ArgumentParser
import Foundation
import HangarWorker

/// `hangar-worker xcode-license …`: the root helper that accepts Xcode's license after an update (`XcodeLicenseHelper`).
struct XcodeLicenseCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "xcode-license", abstract: "Lets Hangar accept the license of every later Xcode on this Mac.",
        subcommands: [Install.self, Uninstall.self, Status.self])

    struct Install: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Installs the license helper as a LaunchDaemon (run it with sudo, once per Mac; safe to run again).",
            discussion: """
                \(XcodeLicenseHelper.consent)

                Writes \(XcodeLicenseHelper.scriptPath) and \(XcodeLicenseHelper.daemonPath). The helper runs nothing that \
                belongs to Xcode: it reads its version and license number and records them as `xcodebuild -license accept` does.
                """)

        @Flag(help: "Print the files and the commands without changing anything (needs no sudo).")
        var dryRun = false

        func run() async throws {
            VMCommand.say(XcodeLicenseHelper.consent)
            try XcodeLicenseCommand.install(dryRun: dryRun)
        }
    }

    struct Uninstall: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Removes the license helper (run it with sudo). Licenses accepted so far stay accepted.")

        @Flag(help: "Print the commands without running them (needs no sudo).")
        var dryRun = false

        func run() async throws {
            if dryRun { return XcodeLicenseCommand.show(XcodeLicenseHelper.uninstallCommands) }
            try XcodeLicenseCommand.requireRoot("uninstall")
            for command in XcodeLicenseHelper.uninstallCommands where isLoaded || !command.contains("bootout") {
                guard VMCommand.Setup.run(command) == 0 || command.contains("bootout") else {
                    throw VMCommand.fail("\(command.joined(separator: " ")) failed")
                }
            }
            VMCommand.say("removed: a new Xcode license on this Mac waits for you again")
        }
    }

    struct Status: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Says whether the license helper is installed and current. Exit status: 0 it is, 1 it is not.")

        func run() async throws {
            let install = WorkerCommandLine.current().asRoot("xcode-license", "install")
            switch XcodeLicenseHelper.state() {
            case .installed where isLoaded: VMCommand.say("installed: Hangar accepts the license of a new Xcode on this Mac")
            case .installed: throw VMCommand.fail("the license helper is installed but not loaded: run `\(install)`")
            case .outdated: throw VMCommand.fail("the license helper is not this worker's version: run `\(install)`")
            case .missing: throw VMCommand.fail("the license helper is not installed: run `\(install)`")
            }
        }
    }

    static var isLoaded: Bool {
        VMCommand.Setup.succeeds(["/bin/launchctl", "print", "system/" + XcodeLicenseHelper.daemonLabel])
    }

    static func show(_ commands: [[String]]) {
        for command in commands { VMCommand.say("sudo " + command.map(GuestSSH.quote).joined(separator: " ")) }
    }

    static func requireRoot(_ command: String) throws {
        guard geteuid() == 0 else {
            throw VMCommand.fail("run it with sudo: \(WorkerCommandLine.current().asRoot("xcode-license", command))")
        }
    }

    /// Writes the helper's files, only when they are not there yet or differ, and loads it. For root.
    static func install(dryRun: Bool = false) throws {
        let support = (XcodeLicenseHelper.scriptPath as NSString).deletingLastPathComponent
        // Only root may write the staged files, so not in a temporary directory another process of the user could reach.
        let staging = support + "/xcode-license-install." + UUID().uuidString
        if dryRun {
            for file in XcodeLicenseHelper.files { VMCommand.say("# \(file.path)\n\(file.content)") }
            VMCommand.say("# commands (each with sudo):")
            return show(XcodeLicenseHelper.installCommands(staging: staging))
        }
        try requireRoot("install")
        let current = XcodeLicenseHelper.state() == .installed
        if current, isLoaded { return VMCommand.say("already installed") }
        let files = FileManager.default
        try files.createDirectory(atPath: support, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let owner = try files.attributesOfItem(atPath: support)
        guard (owner[.ownerAccountID] as? NSNumber)?.intValue == 0, ((owner[.posixPermissions] as? NSNumber)?.intValue ?? 0o777) & 0o022 == 0
        else { throw VMCommand.fail("\(support) is not root's own: remove it, then run this again") }
        try files.createDirectory(atPath: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(atPath: staging) }
        for file in XcodeLicenseHelper.files {
            try Data(file.content.utf8).write(to: URL(fileURLWithPath: staging + "/" + file.staged))
        }
        let commands = current ? XcodeLicenseHelper.loadCommands : XcodeLicenseHelper.installCommands(staging: staging)
        for command in commands where isLoaded || !command.contains("bootout") {
            // launchd may need a moment to let go of the one that ran before.
            var tries = command.contains("bootstrap") ? 5 : 1
            while VMCommand.Setup.run(command) != 0, !command.contains("bootout") {
                tries -= 1
                guard tries > 0 else { throw VMCommand.fail("\(command.joined(separator: " ")) failed") }
                sleep(1)
            }
        }
        VMCommand.say("installed: Hangar accepts the license of a new Xcode on this Mac. To undo it: \(WorkerCommandLine.current().asRoot("xcode-license", "uninstall"))")
    }
}
