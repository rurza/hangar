import Foundation
import HangarCore
import Testing

@testable import HangarWorker

@Suite struct VMImageImporterTests {
    @Test func referencesMustBeParseableAndArePinnedByDigest() throws {
        let reference = try #require(OCIReference(VMImageImporter.defaultVanilla))
        #expect(reference.registry == "ghcr.io")
        #expect(reference.repository == "cirruslabs/macos-tahoe-vanilla")
        #expect(reference.tag == "26.6.2")
        #expect(reference.digest?.hasPrefix("sha256:eeec54bf") == true)
        #expect(reference.description == VMImageImporter.defaultVanilla)
        #expect(OCIReference("ghcr.io/cirruslabs/macos-tahoe-vanilla:26.6.2")?.digest == nil)
        #expect(OCIReference("no-registry") == nil)
        #expect(OCIReference("ghcr.io/x@sha256:short") == nil)
    }

    @Test func anUnpinnedReferenceIsRefusedBeforeAnyDownload() async throws {
        let fixture = try VMFixture()
        defer { fixture.cleanUp() }
        let importer = VMImageImporter(floorGB: 40, progress: { _ in })
        await #expect(throws: VMImportError.notPinned("ghcr.io/cirruslabs/macos-tahoe-vanilla:26.6.2")) {
            try await importer.importImage(
                OCIReference("ghcr.io/cirruslabs/macos-tahoe-vanilla:26.6.2")!, as: "v", into: fixture.storage)
        }
        await #expect(throws: VMImportError.exists("xcode-27.2")) {
            try await importer.importImage(OCIReference(VMImageImporter.defaultVanilla)!, as: "xcode-27.2", into: fixture.storage)
        }
    }

    @Test func theRegistrysChallengeNamesWhereToGetAToken() {
        let fields = Registry.challengeFields(#"Bearer realm="https://ghcr.io/token",service="ghcr.io",scope="repository:cirruslabs/x:pull""#)
        #expect(fields == ["realm": "https://ghcr.io/token", "service": "ghcr.io", "scope": "repository:cirruslabs/x:pull"])
        #expect(Registry.challengeFields("Basic realm=x").isEmpty)
    }

    @Test func aChunkDecompressesIntoPlaceLeavingZerosAsHoles() throws {
        let directory = NSTemporaryDirectory() + "hangar-oci-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        // 4 MiB: a marker, zeros, a marker.
        var plain = Data(count: 4 << 20)
        plain.replaceSubrange(0..<5, with: Data("start".utf8))
        plain.replaceSubrange((plain.count - 3)..<plain.count, with: Data("end".utf8))
        let compressed = try (plain as NSData).compressed(using: .lz4) as Data
        let blob = URL(fileURLWithPath: directory + "/blob")
        try compressed.write(to: blob)
        let disk = directory + "/disk.img"
        FileManager.default.createFile(atPath: disk, contents: nil)
        let descriptor = open(disk, O_RDWR)
        defer { close(descriptor) }
        let offset: Int64 = 1 << 20
        ftruncate(descriptor, offset + Int64(plain.count))
        let layer = OCIManifest.Layer(
            mediaType: OCIManifest.diskType, digest: "sha256:" + SHA256File.hex(of: compressed), size: Int64(compressed.count),
            annotations: [OCIManifest.uncompressedDigest: "sha256:" + SHA256File.hex(of: plain)])
        try VMImageImporter.decompress(file: blob, layer: layer, offset: offset, into: descriptor)

        let written = try #require(FileManager.default.contents(atPath: disk))
        #expect(written.count == Int(offset) + plain.count)
        #expect(written[Int(offset)..<Int(offset) + 5] == Data("start".utf8))
        #expect(written.suffix(3) == Data("end".utf8))
        // Only the two marker blocks were written.
        var info = stat()
        stat(disk, &info)
        #expect(Int(info.st_blocks) * 512 <= 4 * 64 * 1024)

        let corrupt = OCIManifest.Layer(mediaType: layer.mediaType, digest: "sha256:" + String(repeating: "0", count: 64), size: layer.size)
        #expect(throws: VMImportError.self) { try VMImageImporter.decompress(file: blob, layer: corrupt, offset: 0, into: descriptor) }
    }

    @Test func zeroDetectionLooksAtEveryByte() {
        var bytes = [UInt8](repeating: 0, count: 100)
        bytes.withUnsafeBytes { #expect(VMImageImporter.isZero($0)) }
        bytes[99] = 1
        bytes.withUnsafeBytes { #expect(!VMImageImporter.isZero($0)) }
    }
}

@Suite(.timeLimit(.minutes(1))) struct VMImageBuilderTests {
    @Test func runtimesAreReadFromSimctlsJSON() {
        let json = #"{"runtimes":[{"name":"iOS 27.2","isAvailable":true},{"name":"watchOS 27.0","isAvailable":false},{"name":"visionOS 27.1"}]}"#
        #expect(VMImageBuilder.runtimeNames(fromJSON: Data(json.utf8)) == ["iOS 27.2", "visionOS 27.1"])
        #expect(VMImageBuilder.runtimeNames(fromJSON: Data("nope".utf8)).isEmpty)
    }

    @Test func theXcodeVersionComesFromItsVersionPlist() throws {
        let path = NSTemporaryDirectory() + "Xcode-\(UUID().uuidString).app"
        try FileManager.default.createDirectory(atPath: path + "/Contents", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let plist: [String: Any] = ["CFBundleShortVersionString": "27.2", "ProductBuildVersion": "17C52"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: URL(fileURLWithPath: path + "/Contents/version.plist"))
        let version = try VMImageBuilder.xcodeVersion(at: path)
        #expect(version.version == "27.2" && version.build == "17C52")
        #expect(throws: VMImageBuildError.self) { try VMImageBuilder.xcodeVersion(at: "/nonexistent") }
    }

    @Test func theVanillaPasswordIsOnlyInTheAskpassScript() {
        #expect(VMImageBuilder.askpass == "#!/bin/sh\necho admin\n")
    }

    private struct Setup {
        let fixture: VMFixture
        let runner = RecordingProcessRunner()
        let engine = FakeEngine()
        var xcode: String { fixture.root + "/Applications/Xcode.app" }
        var builder: VMImageBuilder {
            var host = fixture.host(engine, runner: runner)
            host.clock = ImmediateClock()
            return VMImageBuilder(host: host, progress: { _ in })
        }
        var images: [String] {
            get throws { try FileManager.default.contentsOfDirectory(atPath: fixture.storage.images).sorted() }
        }

        init() throws {
            fixture = try VMFixture()
            try fixture.addImage("vanilla", xcode: nil, build: nil, buildUser: nil)
            try XcodeLocatorTests.makeXcode(
                in: URL(fileURLWithPath: fixture.root + "/Applications"), name: "Xcode.app", version: "27.3", build: "17D50")
            // The guest's keys and address exist already: the build gets as far as the copy.
            try FileManager.default.createDirectory(atPath: fixture.storage.keys, withIntermediateDirectories: true)
            for key in [fixture.storage.privateKey, fixture.storage.publicKey] {
                try Data("key".utf8).write(to: URL(fileURLWithPath: key))
            }
            let mac = VMMACAddress.leaseForm(VMMACAddress.forSlot(0xb0, machine: fixture.machineName))
            let lease = "{\n\tname=vm\n\tip_address=192.168.64.99\n\thw_address=1,\(mac)\n\tidentifier=1,\(mac)\n\tlease=0x6a000000\n}\n"
            try lease.write(toFile: fixture.leases, atomically: true, encoding: .utf8)
        }

        func build() async throws -> VMImage {
            try await builder.build(from: "vanilla", xcodePath: xcode, name: nil, platforms: [])
        }
    }

    /// The incident: an Xcode downloaded with Safari is quarantined, and the first `xcodebuild` in the guest waited for
    /// ever for someone to answer Gatekeeper. The script runs here for real, with a `sudo` that does nothing.
    @Test func theCopyInTheGuestLosesItsQuarantineBeforeItGetsItsPlace() async throws {
        let root = NSTemporaryDirectory() + "hangar-install-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: root) }
        let fileManager = FileManager.default
        for directory in ["bin", "host/My Xcode.app/Contents", "guest"] {
            try fileManager.createDirectory(atPath: root + "/" + directory, withIntermediateDirectories: true)
        }
        try "#!/bin/sh\nshift\nexec \"$@\"\n".write(toFile: root + "/bin/sudo", atomically: true, encoding: .utf8)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root + "/bin/sudo")
        let tool = "My Xcode.app/Contents/xcodebuild"
        try Data("tool".utf8).write(to: URL(fileURLWithPath: root + "/host/" + tool))
        try fileManager.createSymbolicLink(atPath: root + "/host/My Xcode.app/dangling", withDestinationPath: "nowhere")
        for (name, value) in [("com.apple.quarantine", "01c1;00000000;Safari;X"), ("com.example.signature", "kept")] {
            #expect(setxattr(root + "/host/" + tool, name, value, value.utf8.count, 0, 0) == 0)
        }
        func install(_ script: String) async throws -> Int32 {
            let quoted = GuestSSH.quote(root + "/host")
            return try await LiveProcessRunner().run(ProcessCommand(
                executable: "/bin/sh", arguments: ["-c", "tar -C \(quoted) -cf - 'My Xcode.app' | (\(script))"],
                environment: ["PATH": root + "/bin:/usr/bin:/bin:/usr/sbin:/sbin"]), onLine: { _ in }).exitCode
        }
        func has(_ name: String, _ path: String) -> Bool { getxattr(path, name, nil, 0, 0, 0) >= 0 }
        let script = VMImageBuilder.installScript(bundle: "My Xcode.app", applications: root + "/guest")
        let installed = root + "/guest/Xcode.app/Contents/xcodebuild"
        #expect(try await install(script) == 0)
        #expect(!has("com.apple.quarantine", installed) && has("com.example.signature", installed))
        #expect(try fileManager.contentsOfDirectory(atPath: root + "/guest") == ["Xcode.app"])

        // Were the flag to survive, the bundle would never get to where something runs it.
        try fileManager.removeItem(atPath: root + "/guest/Xcode.app")
        #expect(try await install(script.replacingOccurrences(of: "xattr -s -d", with: "true")) != 0)
        #expect(!fileManager.fileExists(atPath: root + "/guest/Xcode.app"))
        // This Mac's own copy keeps its flag.
        #expect(has("com.apple.quarantine", root + "/host/" + tool))
    }

    /// Without Gatekeeper in the guest, only an Xcode Apple signed goes into an image.
    @Test func anXcodeAppleDidNotSignIsNotBuiltIn() async throws {
        let setup = try Setup()
        defer { setup.fixture.cleanUp() }
        setup.runner.script({ $0.executable == "/usr/bin/codesign" }, lines: ["\(setup.xcode): a sealed resource is missing or invalid"], exitCode: 1)
        await #expect(throws: VMImageBuildError.notApplesXcode(
            setup.xcode, detail: "\(setup.xcode): a sealed resource is missing or invalid")
        ) { try await setup.build() }
        #expect(setup.engine.machines.isEmpty)
        #expect(try setup.images == ["vanilla", "xcode-27.2"])
    }

    /// Apple's requirement language, checked by codesign itself against things that are not Xcode.
    @Test func onlyXcodePassesTheRequirement() async throws {
        await #expect(throws: VMImageBuildError.self) { try await XcodeSignature(runner: LiveProcessRunner()).verify("/bin/ls") }
        let parsed = try await LiveProcessRunner().run(
            ProcessCommand(executable: "/usr/bin/csreq", arguments: ["-r=" + XcodeSignature.requirement, "-t"]), onLine: { _ in })
        #expect(parsed.exitCode == 0, "\(parsed.output)")
    }

    /// A guest that hangs fails the attempt with the step's name, and its VM and files go.
    @Test func aStepThatHangsEndsTheBuild() async throws {
        let setup = try Setup()
        defer { setup.fixture.cleanUp() }
        let firstLaunch: @Sendable (ProcessCommand) -> Bool = { $0.arguments.last?.contains("-runFirstLaunch") == true }
        setup.runner.scriptHang(firstLaunch)
        let clock = ExpiringClock()
        var builder = setup.builder
        builder.limitClock = clock
        let task = Task { [builder] in try await builder.build(from: "vanilla", xcodePath: setup.xcode, name: nil, platforms: []) }
        await WorkerLoopTests.eventually { setup.runner.commands.contains(where: firstLaunch) }
        let expiring = Task {
            while !Task.isCancelled {
                clock.expire()
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        defer { expiring.cancel() }
        await #expect(throws: VMImageBuildError.timedOut(
            step: "select Xcode, accept its license and run its first launch", limit: .seconds(1800))) {
            // The suite's limit has to end the build too, should no other one.
            try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        }
        #expect(setup.engine.machines.first?.calls == [.start, .stop])
        #expect(try setup.images == ["vanilla", "xcode-27.2"])
    }

    @Test func aBaseWithTooOldAMacOSFailsBeforeAnythingIsCopied() async throws {
        let setup = try Setup()
        defer { setup.fixture.cleanUp() }
        try XcodeLocatorTests.makeXcode(
            in: URL(fileURLWithPath: setup.fixture.root + "/Applications"), name: "Xcode.app", version: "27.4", build: "17E10",
            minimumMacOS: "26.10")
        await #expect(throws: VMImageBuildError.macOSTooOld(xcode: "27.4", needs: "26.10", base: "vanilla", has: "26.6.2 (25G83)")) {
            try await setup.build()
        }
        #expect(setup.engine.machines.isEmpty)
    }

    /// The worker stops in the middle of the copy: the VM is stopped and nothing half-made stays.
    @Test func aCancelledBuildStopsItsVMAndLeavesNoPartial() async throws {
        let setup = try Setup()
        defer { setup.fixture.cleanUp() }
        setup.runner.scriptHang { $0.executable == "/bin/sh" }
        let task = Task { try await setup.build() }
        await WorkerLoopTests.eventually { setup.runner.commands.contains { $0.executable == "/bin/sh" } }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(setup.engine.machines.first?.calls == [.start, .stop])
        #expect(try setup.images == ["vanilla", "xcode-27.2"])
    }

    /// The App Store replaces Xcode under the copy: an image of half of each must not be kept.
    @Test func anXcodeReplacedDuringTheCopyIsNotKept() async throws {
        let setup = try Setup()
        defer { setup.fixture.cleanUp() }
        setup.runner.script({ [fixture = setup.fixture] command in
            guard command.executable == "/bin/sh" else { return false }
            try? XcodeLocatorTests.makeXcode(
                in: URL(fileURLWithPath: fixture.root + "/Applications"), name: "Xcode.app", version: "27.4", build: "17E10")
            return true
        }, lines: [])
        await #expect(throws: VMImageBuildError.xcodeChanged(setup.xcode)) { try await setup.build() }
        #expect(try setup.images == ["vanilla", "xcode-27.2"])
    }

    /// Two builds of one image (the worker's and one by hand) must not delete each other's files.
    @Test func anImageBeingAssembledIsLeftToItsBuilder() async throws {
        let setup = try Setup()
        defer { setup.fixture.cleanUp() }
        let partial = setup.fixture.storage.partialImage("xcode-27.3").path
        try FileManager.default.createDirectory(atPath: partial, withIntermediateDirectories: true)
        let lock = try VMPartialLock(partial)
        defer { lock.release() }
        try Data("half".utf8).write(to: URL(fileURLWithPath: partial + "/disk.img"))
        await #expect(throws: VMImageBuildError.beingBuilt("xcode-27.3")) { try await setup.build() }
        #expect(FileManager.default.contents(atPath: partial + "/disk.img") == Data("half".utf8))
    }

    @Test func buildingNeedsABaseImage() async throws {
        let fixture = try VMFixture()
        defer { fixture.cleanUp() }
        let builder = VMImageBuilder(host: fixture.host(FakeEngine()), progress: { _ in })
        await #expect(throws: VMImageBuildError.noBaseImage("vanilla-26.6.2")) {
            _ = try await builder.build(from: "vanilla-26.6.2", xcodePath: "/Applications/Xcode.app", name: nil, platforms: [])
        }
    }
}

@Suite struct VMDiskGrowthTests {
    @Test func aDiskGrowsToTheAskedSizeAndNeverShrinks() throws {
        let disk = FileManager.default.temporaryDirectory.appendingPathComponent("grow-\(UUID().uuidString).img").path
        defer { try? FileManager.default.removeItem(atPath: disk) }
        FileManager.default.createFile(atPath: disk, contents: Data(count: 1_000))
        func size() throws -> Int64 { try #require(FileManager.default.attributesOfItem(atPath: disk)[.size] as? NSNumber).int64Value }

        try VMImageBuilder.grow(disk, toGB: 2)
        #expect(try size() == 2_000_000_000)
        try VMImageBuilder.grow(disk, toGB: 1)
        #expect(try size() == 2_000_000_000)
    }
}
