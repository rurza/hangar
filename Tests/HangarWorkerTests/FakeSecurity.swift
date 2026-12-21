import Clocks
import Foundation
import HangarCore
import Synchronization

@testable import HangarWorker

/// `/usr/bin/security` over a search list in memory and keychain files a test made: enough to see what an export
/// leaves on the list. The user's real keychains are never touched. Every other command goes to `recording`, where a
/// test scripts it; it leaves an exported app for `-exportArchive`.
///
/// Like the real runner, it refuses to start a command in a cancelled task. It gives way before it answers, so two
/// exports that did not take turns would overlap. With `whileChanging` set, a command that changes the list empties it
/// first, as `security` does, and waits there: one whose task is cancelled meanwhile never writes the new list.
final class FakeSecurity: ProcessRunner {
    struct State {
        var searchList = ["/Users/me/Library/Keychains/login.keychain-db", "/Users/me/Library/Keychains/work.keychain-db"]
        /// The valid identities in each keychain, by path. One of Hangar's has `lent`.
        var identities: [String: String] = [:]
        var lent: String? = FakeSecurity.lentName
        var listFails = false
        var deleteFails = false
        /// Awaited in the middle of every change of the list, while the list is empty.
        var whileChanging: (@Sendable () async -> Void)?
        /// The next command that starts like this (`asked`) fails and leaves the list empty.
        var emptiesList: String?
        /// Every command that starts like this (`asked`) never answers, and ends only when it is stopped.
        var hangs: String?
        var commands: [ProcessCommand] = []
        /// The search list whenever an export ran.
        var listAtExport: [[String]] = []
    }

    static let lentName = "Developer ID Application: Acme Ltd (TEAM123)"

    let recording = RecordingProcessRunner()
    let state = Mutex(State())

    var searchList: [String] { state.withLock { $0.searchList } }
    var commands: [ProcessCommand] { state.withLock { $0.commands } }
    var listAtExport: [[String]] { state.withLock { $0.listAtExport } }
    /// What `security` was asked, `-i` lines included, without the password and with each file by its name.
    var asked: [String] {
        commands.filter { $0.executable == "/usr/bin/security" }.map(Self.line)
    }

    private static func line(_ command: ProcessCommand) -> String {
        (command.standardInput?.value ?? command.arguments.joined(separator: " "))
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: " ").map { word in
                let bare = word.trimmingCharacters(in: ["\""])
                return bare.hasPrefix("/") ? (bare as NSString).lastPathComponent : bare
            }
            .joined(separator: " ")
    }

    func run(_ command: ProcessCommand, onLine: @escaping @Sendable (String) -> Void) async throws -> ProcessOutcome {
        try Task.checkCancellation()
        state.withLock { $0.commands.append(command) }
        guard command.executable == "/usr/bin/security" else {
            if command.arguments.contains("-exportArchive"), let index = command.arguments.firstIndex(of: "-exportPath") {
                state.withLock { $0.listAtExport.append($0.searchList) }
                try FileManager.default.createDirectory(
                    atPath: command.arguments[index + 1] + "/Demo.app", withIntermediateDirectories: true)
            }
            return try await recording.run(command, onLine: onLine)
        }
        if let hangs = state.withLock({ $0.hangs }), Self.line(command).hasPrefix(hangs) {
            while true { try await Task.sleep(for: .seconds(3600)) }
        }
        if let refused = empty(for: command) { return refused }
        if command.arguments.contains("-s") || command.arguments.first == "delete-keychain",
            let wait = state.withLock({ $0.whileChanging })
        {
            let old = state.withLock { state in
                defer { state.searchList = [] }
                return state.searchList
            }
            await wait()
            try Task.checkCancellation()
            state.withLock { $0.searchList = old }
        }
        let answer = answer(to: command)
        for _ in 0..<20 { await Task.yield() }
        return answer
    }

    private func empty(for command: ProcessCommand) -> ProcessOutcome? {
        state.withLock { state in
            guard let line = state.emptiesList, Self.line(command).hasPrefix(line) else { return nil }
            state.emptiesList = nil
            state.searchList = []
            return ProcessOutcome(exitCode: 1, output: "")
        }
    }

    private func answer(to command: ProcessCommand) -> ProcessOutcome {
        let arguments = command.arguments
        return state.withLock { state in
            func ok(_ lines: [String] = []) -> ProcessOutcome { ProcessOutcome(exitCode: 0, output: lines.joined(separator: "\n")) }
            if let input = command.standardInput?.value {
                if input.hasPrefix("create-keychain "), let path = input.split(separator: "\"").dropFirst().first {
                    FileManager.default.createFile(atPath: String(path), contents: Data())
                    state.identities[String(path)] = state.lent
                }
                return ok()
            }
            switch arguments.first {
            case "list-keychains" where arguments.contains("-s"):
                state.searchList = Array(arguments.drop { $0 != "-s" }.dropFirst())
                return ok()
            case "list-keychains":
                return state.listFails ? ProcessOutcome(exitCode: 1, output: "") : ok(state.searchList.map { "    \"\($0)\"" })
            case "delete-keychain":
                if state.deleteFails { return ProcessOutcome(exitCode: 1, output: "") }
                try? FileManager.default.removeItem(atPath: arguments[1])
                state.searchList.removeAll { $0 == arguments[1] }
                return ok()
            case "find-identity":
                let keychains = arguments.dropFirst(4).isEmpty ? state.searchList : Array(arguments.dropFirst(4))
                let names = keychains.compactMap { state.identities[$0] }
                return ok(names.enumerated().map { "  \($0 + 1)) \(String(repeating: "A", count: 40)) \"\($1)\"" })
            default: return ok()
            }
        }
    }
}

extension TestClock<Duration> {
    /// Runs `body` while a second passes on the clock every millisecond.
    func ticking<Value: Sendable>(_ body: () async -> Value) async -> Value {
        let ticker = Task {
            while !Task.isCancelled {
                await advance(by: .seconds(1))
                try? await Task.sleep(for: .milliseconds(1))
            }
        }
        defer { ticker.cancel() }
        return await body()
    }
}
