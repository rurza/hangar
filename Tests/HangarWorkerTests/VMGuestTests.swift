import Foundation
import HangarCore
import Synchronization
import Testing

@testable import HangarWorker

@Suite(.timeLimit(.minutes(1))) struct VMSigningTests {
    static func directory() throws -> String {
        let path = NSTemporaryDirectory() + "hangar-vm-signing-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    @Test func theIdentityIsKeptInTwoPrivateFiles() throws {
        let directory = try Self.directory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let store = VMIdentityStore(dataDirectory: directory)
        #expect(try store.load() == nil)
        try store.save(p12: Data("p12".utf8), password: SensitiveText("pa ss\"word"))
        #expect(try store.load() == GuestIdentity(p12: Data("p12".utf8), password: "pa ss\"word"))
        for path in [store.file, store.passwordFile] {
            #expect(try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int == 0o600)
        }
        #expect("\(try store.load()!)" == "<identity>")
        store.remove()
        #expect(!store.exists)
    }

    /// `security -i` that creates the keychain file a `create-keychain` names.
    final class CreatingRunner: ProcessRunner {
        let recording = RecordingProcessRunner()
        var commands: [ProcessCommand] { recording.commands }

        func run(_ command: ProcessCommand, onLine: @escaping @Sendable (String) -> Void) async throws -> ProcessOutcome {
            if let input = command.standardInput?.value, input.hasPrefix("create-keychain "), let quote = input.firstIndex(of: "\"") {
                let path = input[input.index(after: quote)...].prefix { $0 != "\"" }
                FileManager.default.createFile(atPath: String(path), contents: Data())
            }
            return try await recording.run(command, onLine: onLine)
        }
    }

    @Test func theGuestsKeychainIsCreatedImportedAndAllowedForCodesign() async throws {
        let directory = try Self.directory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let runner = CreatingRunner()
        let keychain = try await GuestKeychain.install(
            GuestIdentity(p12: Data("p12".utf8), password: "id \"pw\""), directory: directory + "/kc", runner: runner,
            password: SensitiveText("kcpw"))

        #expect(keychain.path == directory + "/kc/job.keychain-db")
        let inputs = runner.commands.compactMap(\.standardInput?.value)
        #expect(inputs.first == "create-keychain -p kcpw \"\(keychain.path)\"\n")
        // The .p12 is split first: `-x` is ignored for a .p12, so the key is imported on its own.
        let openssl = runner.commands.filter { $0.executable == "/usr/bin/openssl" }
        #expect(openssl.map { Array($0.arguments.prefix(1)) } == [["pkcs12"], ["rsa"], ["pkcs12"]])
        #expect(openssl.filter { $0.arguments.contains("-passin") }.allSatisfy {
            $0.arguments.contains("stdin") && $0.standardInput?.value == "id \"pw\"\n"
        })
        let imports = inputs.filter { $0.hasPrefix("import ") }
        #expect(imports.count == 2)
        let key = try #require(imports.first)
        #expect(key.contains("identity-key.pem") && key.contains("-t priv -f openssl -x -T /usr/bin/codesign\n"))
        #expect(!imports.contains { $0.contains("/usr/bin/security") || $0.contains("-P ") })
        #expect(imports.last?.contains("identity-certificates.pem\" -k") == true)
        #expect(imports.last?.hasSuffix("-t cert -f pemseq\n") == true)
        #expect(inputs.contains { $0.hasPrefix("set-key-partition-list -S apple-tool:,apple:,codesign:") })
        #expect(runner.commands.contains { $0.arguments == ["set-keychain-settings", keychain.path] })
        #expect(runner.commands.contains { $0.arguments.starts(with: ["default-keychain", "-d", "user", "-s"]) })
        #expect(!runner.commands.contains { $0.arguments.joined().contains("kcpw") || $0.arguments.joined().contains("pw\"") })
        // Nothing but the keychain is left: no .p12, no key or certificate file, and no password file.
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory + "/kc") == ["job.keychain-db"])
        #expect(try keychain.readPassword() == SensitiveText("kcpw"))
    }

    @Test func aTestJobGetsAKeychainWithoutAnIdentity() async throws {
        let directory = try Self.directory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let runner = CreatingRunner()
        _ = try await GuestKeychain.install(nil, directory: directory, runner: runner)
        #expect(!runner.commands.contains { $0.standardInput?.value.hasPrefix("import ") == true })
    }
}

@Suite(.timeLimit(.minutes(1))) struct GuestJobTests {
    @Test func theBundleTravelsAsOneJSONLine() throws {
        let bundle = GuestJobBundle(
            assignment: WorkerLoopTests.assignment(), token: "hgj_t", serverURL: URL(string: "http://127.0.0.1:8787")!,
            identity: GuestIdentity(p12: Data([0, 1, 2]), password: "pw"), vmNote: "VM: restored", machineName: "mini (VM)")
        let line = String(decoding: try JSONCoding.encoder.encode(bundle), as: UTF8.self)
        #expect(!line.contains("\n"))
        #expect(try JSONCoding.decoder.decode(GuestJobBundle.self, from: Data(line.utf8)) == bundle)
    }

    @Test func controlLinesRoundTrip() {
        #expect(GuestControl(line: "cancel") == .cancel(reason: nil))
        #expect(GuestControl(line: "cancel timed out") == .cancel(reason: "timed out"))
        #expect(GuestControl(line: GuestControl.cancel(reason: "a\nb").line) == .cancel(reason: "a b"))
        #expect(GuestControl(line: "anything else") == nil)
    }

    static let answer = JobProvisioning(
        profiles: [
            JobProvisioningProfile(bundleID: "com.acme.app", name: "Hangar com.acme.app", uuid: "AB-12", isMac: false, content: Data([1, 2, 3]))
        ],
        missing: [MissingProfile(bundleID: "com.other.widget", reason: "belongs to Other")],
        developmentKey: AppStoreConnectKey(keyID: "K1", issuerID: "I1", privateKey: "-----BEGIN PRIVATE KEY-----\nsecret\n-----END"),
        notes: ["created development profile Hangar com.acme.app"], teamID: "TEAM1")

    @Test func provisioningLinesRoundTrip() throws {
        for request in [
            GuestProvisioningRequest(platform: .iOS, bundleIDs: ["com.acme.app", "com.acme.app.widget"]),
            GuestProvisioningRequest(platform: .macOS, bundleIDs: nil),
        ] {
            let line = GuestJobRunner.provisioningLine(request)
            #expect(line.hasPrefix("hangar-provisioning {"))
            #expect(!line.contains("\n"))
            #expect(GuestJobRunner.parseProvisioningRequest(line) == request)
        }
        #expect(!GuestJobRunner.provisioningLine(GuestProvisioningRequest(platform: .iOS, bundleIDs: nil)).contains("bundleIDs"))
        #expect(GuestJobRunner.parseProvisioningRequest("hangar-result {}") == nil)

        let reply = GuestControl.provisioning(Self.answer).line
        #expect(reply.hasPrefix("provisioning {"))
        #expect(!reply.contains("\n"))
        #expect(GuestControl(line: reply) == .provisioning(Self.answer))
        #expect(GuestControl(line: GuestControl.provisioningFailed("a\nb").line) == .provisioningFailed("a b"))
        #expect(GuestControl.provisioningFailed("no key").line == "provisioning-failed no key")
        // A reply the guest cannot read ends the wait rather than leaving it to the timeout, without echoing the line.
        guard case .provisioningFailed(let reason) = GuestControl(line: "provisioning {not json secret") else {
            Issue.record("an unreadable reply was not a failure")
            return
        }
        #expect(!reason.contains("secret"))
        // The development key never shows in a description of the reply.
        for described in [String(describing: GuestControl.provisioning(Self.answer)), String(reflecting: GuestControl.provisioning(Self.answer)),
                          String(describing: GuestProvisioningReply.answer(Self.answer))] {
            #expect(!described.contains("secret"))
        }
    }

    @Test func aReplyThatCameFirstIsReturnedAtOnce() async {
        let reader = GuestControlReader()
        reader.apply(.provisioning(Self.answer))
        reader.apply(.provisioningFailed("too late"))
        #expect(await reader.provisioningReply() == .answer(Self.answer))
        let failed = GuestControlReader()
        failed.apply(.provisioningFailed("no development key"))
        failed.apply(.provisioning(Self.answer))
        #expect(await failed.provisioningReply() == .failed("no development key"))
        let cancelled = GuestControlReader()
        cancelled.apply(.cancel(reason: "stop"))
        #expect(await cancelled.provisioningReply() == .cancelled)
    }

    @Test func aCancelOrAVanishedHostEndsTheWait() async {
        for end in [{ (reader: GuestControlReader) in reader.apply(.cancel(reason: "stop")) }, { $0.hostGone() }] {
            // The reader says when the waiter is parked, so the cancel lands on a suspended wait.
            let (parked, signal) = AsyncStream.makeStream(of: Void.self)
            let reader = GuestControlReader(onWait: { signal.yield() })
            let waiting = Task { await reader.provisioningReply() }
            var iterator = parked.makeAsyncIterator()
            await iterator.next()
            end(reader)
            #expect(await waiting.value == .cancelled)
        }
    }

    @Test func aLargeReplyArrivesWholeThroughThePipe() async throws {
        let content = Data((0..<16 * 1024).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        var answer = Self.answer
        answer.profiles = (0..<64).map {
            JobProvisioningProfile(bundleID: "com.acme.app.ext\($0)", name: "Hangar \($0)", uuid: "UUID-\($0)", isMac: false, content: content)
        }
        let pipe = Pipe()
        let bundle = GuestJobBundle(
            assignment: WorkerLoopTests.assignment(), token: "hgj_t", serverURL: URL(string: "http://127.0.0.1:8787")!,
            identity: nil, vmNote: nil, machineName: "mini (VM)")
        let bundleLine = try JSONCoding.encoder.encode(bundle) + Data("\n".utf8)
        let replyLine = Data((GuestControl.provisioning(answer).line + "\n").utf8)
        #expect(replyLine.count > 1_000_000)
        let writer = pipe.fileHandleForWriting
        // The pipe holds far less than the reply: write from another thread while the reader drains it.
        let written = Task.detached {
            try writer.write(contentsOf: bundleLine)
            try writer.write(contentsOf: replyLine)
        }
        let reader = GuestControlReader()
        #expect(try reader.readBundle(from: pipe.fileHandleForReading) == bundle)
        #expect(await reader.provisioningReply() == .answer(answer))
        try await written.value
    }

    @Test func theResultLineIsWhatTheHostParses() {
        let result = JobResult(status: .failed, failureReason: "archive failed", outputs: ["x": "y"])
        let line = GuestJobRunner.resultLine(result)
        #expect(line.hasPrefix("hangar-result {"))
        #expect(GuestJobRunner.parseResult(line) == result)
        #expect(GuestJobRunner.parseResult("2026-11-05 info: hangar-result") == nil)
    }

    @Test func theFirstReasonWinsAndAVanishedHostCancels() {
        let reader = GuestControlReader()
        #expect(!reader.isCancelled)
        reader.apply(.cancel(reason: "timeout"))
        reader.hostGone()
        #expect(reader.isCancelled && reader.stopReason == "timeout")
        let orphan = GuestControlReader()
        orphan.hostGone()
        #expect(orphan.stopReason == "the build VM lost its connection to the host's worker")
    }

    @Test func theReaderTakesTheBundleThenWatchesForControlLines() throws {
        let pipe = Pipe()
        let bundle = GuestJobBundle(
            assignment: WorkerLoopTests.assignment(), token: "hgj_t", serverURL: URL(string: "http://127.0.0.1:8787")!,
            identity: nil, vmNote: nil, machineName: "mini (VM)")
        let line = try JSONCoding.encoder.encode(bundle) + Data("\n".utf8)
        try pipe.fileHandleForWriting.write(contentsOf: line)
        let reader = GuestControlReader()
        #expect(try reader.readBundle(from: pipe.fileHandleForReading) == bundle)
        try pipe.fileHandleForWriting.write(contentsOf: Data("cancel stop now\n".utf8))
        let deadline = Date().addingTimeInterval(5)
        while !reader.isCancelled, Date() < deadline { usleep(10_000) }
        #expect(reader.stopReason == "stop now")
    }

    @Test func aMissingBundleIsAnError() throws {
        let pipe = Pipe()
        try pipe.fileHandleForWriting.close()
        #expect(throws: GuestBundleError.self) { try GuestControlReader().readBundle(from: pipe.fileHandleForReading) }
    }

    @Test func theGuestRunsThePipelineWithTheJobTokenAndHomebrewQuiet() async throws {
        let home = NSTemporaryDirectory() + "hangar-guest-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: home) }
        // security creates nothing here, so the job's keychain is missing: the checkout step fails at preparation,
        // after logging the VM note.
        let runner = RecordingProcessRunner()
        let connection = FakeServerConnection()
        let made = Mutex<(URL, String)?>(nil)
        var assignment = WorkerLoopTests.assignment()
        assignment.job.action = WorkflowAction(scheme: "Demo", platform: .iOS, export: .appStoreConnect)
        let bundle = GuestJobBundle(
            assignment: assignment, token: "hgj_t", serverURL: URL(string: "http://127.0.0.1:8787")!, identity: nil,
            vmNote: "VM: restored slot 0's saved state in 4.5 s on mini", machineName: "mini (VM)")
        let outcome = await GuestJobRunner(runner: runner, home: home).run(
            bundle, control: GuestControlReader(), emit: { _ in },
            connection: { url, token in
                made.withLock { $0 = (url, token) }
                return connection
            })
        guard case .finished(let result) = outcome else {
            Issue.record("the guest handed off a job that failed at checkout")
            return
        }
        #expect(made.withLock { $0?.0 } == URL(string: "http://127.0.0.1:8787")!)
        #expect(made.withLock { $0?.1 } == "hgj_t")
        #expect(result.status == .failed)
        #expect(connection.logLines.first == "VM: restored slot 0's saved state in 4.5 s on mini")
        #expect(result.failureReason?.contains("keychain") == true)
        #expect(connection.result == result)
    }

    private static func temporaryHome() throws -> String {
        let home = NSTemporaryDirectory() + "hangar-guest-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        return home
    }

    @Test func theProvisionerEmitsTheRequestThenInstallsTheAnswer() async throws {
        let home = try Self.temporaryHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let reader = GuestControlReader()
        let emitted = Mutex<[String]>([])
        // The host answers only once it has seen the request line.
        let provisioner = GuestJobRunner(runner: RecordingProcessRunner(), home: home, clock: ManualClock())
            .provisioner(control: reader, emit: { line in
                emitted.withLock { $0.append(line) }
                if GuestJobRunner.parseProvisioningRequest(line) != nil { reader.apply(.provisioning(Self.answer)) }
            })
        let request = GuestProvisioningRequest(platform: .iOS, bundleIDs: ["com.acme.demo"])
        #expect(try await provisioner.request(request) == Self.answer)
        #expect(emitted.withLock { $0 }.map(GuestJobRunner.parseProvisioningRequest) == [request])
        for directory in GuestJobRunner.profileDirectories(home: home) {
            #expect(FileManager.default.contents(atPath: directory + "/AB-12.mobileprovision") == Data([1, 2, 3]))
        }
    }

    @Test func theProvisionerGivesUpAfterTheTimeout() async throws {
        let (slept, signal) = AsyncStream.makeStream(of: Void.self)
        let clock = ManualClock(onSleep: { signal.yield() })
        let reader = GuestControlReader()
        let provisioner = GuestJobRunner(
            runner: RecordingProcessRunner(), home: NSTemporaryDirectory(), clock: clock, provisioningTimeout: .seconds(600)
        ).provisioner(control: reader, emit: { _ in })
        let waiting = Task { try await provisioner.request(GuestProvisioningRequest(platform: .iOS, bundleIDs: ["com.acme.demo"])) }
        var iterator = slept.makeAsyncIterator()
        await iterator.next()
        #expect(clock.requested == [.seconds(600)])
        clock.advance(by: .seconds(600))
        await #expect {
            _ = try await waiting.value
        } throws: { error in
            guard case GuestProvisioningError.failed(let reason) = error else { return false }
            return reason == "the host did not answer the request for development profiles within 10 min"
        }
    }

    @Test func aCancelWhileWaitingThrowsCancelled() async throws {
        let (parked, signal) = AsyncStream.makeStream(of: Void.self)
        let reader = GuestControlReader(onWait: { signal.yield() })
        let clock = ManualClock()
        let provisioner = GuestJobRunner(runner: RecordingProcessRunner(), home: NSTemporaryDirectory(), clock: clock)
            .provisioner(control: reader, emit: { _ in })
        let waiting = Task { try await provisioner.request(GuestProvisioningRequest(platform: .iOS, bundleIDs: nil)) }
        var iterator = parked.makeAsyncIterator()
        await iterator.next()
        reader.apply(.cancel(reason: nil))
        await #expect {
            _ = try await waiting.value
        } throws: { error in
            guard case GuestProvisioningError.cancelled = error else { return false }
            return true
        }
        // The timeout stops with the wait.
        #expect(clock.sleeperCount == 0)
    }
}
