import Foundation
import HangarCore
import Testing

@testable import HangarWorker

/// `codesign` itself, on small bundles signed ad hoc: what it says about each kind of damage is what the healing goes by.
@Suite(.timeLimit(.minutes(1))) struct XcodeSignatureTests {
    /// "My Xcode.app" with two bundles and a framework in it, each sealed by itself, as Xcode's parts are.
    private struct Bundle {
        let root: String
        var app: String { root + "/My Xcode.app" }
        static let inner = ["Contents/PlugIns/One.bundle", "Contents/PlugIns/Two.bundle"]
        static let framework = "Contents/Frameworks/Kit.framework"

        init() async throws {
            let temporary = NSTemporaryDirectory() + "hangar-seal-" + UUID().uuidString
            try FileManager.default.createDirectory(atPath: temporary, withIntermediateDirectories: true)
            root = temporary
            for (path, identifier) in [("", "test.xcode")] + Self.inner.map({ ("/" + $0, "test.inner") }) {
                try Self.write(app + path + "/Contents", executable: "MacOS/main", info: "Info.plist", identifier: identifier)
            }
            let kit = app + "/" + Self.framework
            try Self.write(kit + "/Versions/A", executable: "Kit", info: "Resources/Info.plist", identifier: "test.kit")
            for (link, target) in [("Versions/Current", "A"), ("Kit", "Versions/Current/Kit"), ("Resources", "Versions/Current/Resources")] {
                try FileManager.default.createSymbolicLink(atPath: kit + "/" + link, withDestinationPath: target)
            }
            for path in Self.inner.map({ app + "/" + $0 }) + [kit, app] {
                let signed = try await LiveProcessRunner().run(
                    ProcessCommand(executable: "/usr/bin/codesign", arguments: ["--force", "--sign", "-", path]), onLine: { _ in })
                try #require(signed.exitCode == 0, "\(signed.output)")
            }
        }

        private static func write(_ directory: String, executable: String, info: String, identifier: String) throws {
            for folder in ["Resources", (executable as NSString).deletingLastPathComponent] {
                try FileManager.default.createDirectory(atPath: directory + "/" + folder, withIntermediateDirectories: true)
            }
            try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: directory + "/" + executable)
            try Data("sealed".utf8).write(to: URL(fileURLWithPath: directory + "/Resources/sealed.txt"))
            let plist = ["CFBundleExecutable": (executable as NSString).lastPathComponent, "CFBundleIdentifier": identifier]
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
                .write(to: URL(fileURLWithPath: directory + "/" + info))
        }

        func add(_ relative: String, _ text: String = "stray") throws {
            try Data(text.utf8).write(to: URL(fileURLWithPath: app + "/" + relative))
        }

        func has(_ relative: String) -> Bool { FileManager.default.fileExists(atPath: app + "/" + relative) }

        func heal(requirement: String = #"identifier "test.xcode""#) async throws -> [String] {
            try await XcodeSignature(runner: LiveProcessRunner(), requirement: requirement).heal(copy: app, of: "/Applications/Xcode.app")
        }

        func cleanUp() { try? FileManager.default.removeItem(atPath: root) }
    }

    @Test func anIntactCopyLosesNothing() async throws {
        let bundle = try await Bundle()
        defer { bundle.cleanUp() }
        #expect(try await bundle.heal().isEmpty)
    }

    /// The incident: Xcode's build service left a file next to its own executable. `codesign` stops at the first bundle
    /// that is not intact, so files in several take several rounds.
    @Test func filesAddedAnywhereGoAndTheRestStays() async throws {
        let bundle = try await Bundle()
        defer { bundle.cleanUp() }
        let added = [
            "Contents/PlugIns/One.bundle/Contents/MacOS/HeraldUI.dependency-scan.dia",
            "Contents/PlugIns/Two.bundle/Contents/Resources/a file [1]*.txt", "Contents/PlugIns/Two.bundle/Contents/Resources/zażółć",
            "Contents/Frameworks/Kit.framework/Versions/A/Resources/new.txt", "Contents/Frameworks/Kit.framework/loose",
            "Contents/Resources/top.txt", "beside Contents",
        ]
        for path in added { try bundle.add(path) }
        let outside = bundle.root + "/outside.txt"
        try Data("mine".utf8).write(to: URL(fileURLWithPath: outside))
        try FileManager.default.createSymbolicLink(atPath: bundle.app + "/Contents/Resources/link", withDestinationPath: outside)

        let leftOut = try await bundle.heal()
        #expect(Set(leftOut) == Set(added + ["Contents/Resources/link"]))
        for path in leftOut { #expect(!bundle.has(path)) }
        #expect(bundle.has("Contents/Resources/sealed.txt") && bundle.has("Contents/Frameworks/Kit.framework/Resources/sealed.txt"))
        #expect(FileManager.default.contents(atPath: outside) == Data("mine".utf8))
        #expect(try await bundle.heal().isEmpty)
    }

    /// The colour of a Finder tag is an attribute no signature allows.
    @Test func aFinderTagOnTheBundleIsNoReasonToRefuse() async throws {
        let bundle = try await Bundle()
        defer { bundle.cleanUp() }
        var info = [UInt8](repeating: 0, count: 32)
        info[9] = 4
        #expect(setxattr(bundle.app, "com.apple.FinderInfo", info, info.count, 0, 0) == 0)
        #expect(try await bundle.heal().isEmpty)
    }

    @Test(arguments: ["modified", "missing"]) func whatIsSealedMustBeThereUnchanged(_ damage: String) async throws {
        let bundle = try await Bundle()
        defer { bundle.cleanUp() }
        let sealed = "Contents/Resources/sealed.txt"
        if damage == "modified" { try bundle.add(sealed) } else { try FileManager.default.removeItem(atPath: bundle.app + "/" + sealed) }
        // Not hidden by a file that may go.
        try bundle.add("Contents/PlugIns/One.bundle/Contents/Resources/stray")
        await #expect(throws: VMImageBuildError.notApplesXcode(
            "/Applications/Xcode.app", detail: "file \(damage): /Applications/Xcode.app/\(sealed)")
        ) { try await bundle.heal() }
    }

    @Test func anotherSignerIsRefusedEvenAfterHealing() async throws {
        let bundle = try await Bundle()
        defer { bundle.cleanUp() }
        try bundle.add("Contents/Resources/stray")
        await #expect(throws: VMImageBuildError.self) { try await bundle.heal(requirement: XcodeSignature.apple) }
    }

    /// Apple's requirement language, checked by codesign itself against something that is not Xcode.
    @Test func onlyXcodePassesTheRequirement() async throws {
        await #expect(throws: VMImageBuildError.self) {
            try await XcodeSignature(runner: LiveProcessRunner()).heal(copy: "/bin/ls", of: "/bin/ls")
        }
        let parsed = try await LiveProcessRunner().run(
            ProcessCommand(executable: "/usr/bin/csreq", arguments: ["-r=" + XcodeSignature.apple, "-t"]), onLine: { _ in })
        #expect(parsed.exitCode == 0, "\(parsed.output)")
    }

    /// Whatever codesign (or a file's name) says, nothing outside the copy goes, and no round without progress follows.
    @Test func nothingOutsideTheCopyIsRemoved() async throws {
        let bundle = try await Bundle()
        defer { bundle.cleanUp() }
        let outside = bundle.root + "/outside"
        try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: URL(fileURLWithPath: outside + "/file"))
        try FileManager.default.createSymbolicLink(atPath: bundle.app + "/Contents/way-out", withDestinationPath: outside)
        let app = try #require(realpath(bundle.app, nil).map { path in
            defer { free(path) }
            return String(cString: path)
        })
        let runner = RecordingProcessRunner()
        runner.script({ _ in true }, lines: [
            "\(app): a sealed resource is missing or invalid", "file added: \(outside)/file", "file added: \(app)/../outside/file",
            "file added: \(app)/Contents/way-out/file", "file added: \(app)/Contents/gone", "file added: \(app)/Contents/..", "file added: \(app)",
        ], exitCode: 1)
        await #expect(throws: VMImageBuildError.self) {
            try await XcodeSignature(runner: runner).heal(copy: bundle.app, of: "/Applications/Xcode.app")
        }
        #expect(runner.commands.count == 1)
        #expect(FileManager.default.fileExists(atPath: outside + "/file") && bundle.has("Contents/Resources/sealed.txt"))
    }

    /// However many bundles hold strays, only the step's time limit ends the healing, and then at once.
    @Test func theCallersTimeLimitIsTheOnlyOne() async throws {
        let bundle = try await Bundle()
        defer { bundle.cleanUp() }
        let runner = Refilling()
        let healing = Task { try await XcodeSignature(runner: runner).heal(copy: bundle.app, of: "/Applications/Xcode.app") }
        await WorkerLoopTests.eventually { runner.recorder.commands.count > 60 }
        healing.cancel()
        await #expect(throws: CancellationError.self) { try await healing.value }
    }

    /// Adds a file before every answer.
    private struct Refilling: ProcessRunner {
        let recorder = RecordingProcessRunner()

        func run(_ command: ProcessCommand, onLine: @escaping @Sendable (String) -> Void) async throws -> ProcessOutcome {
            _ = try await recorder.run(command, onLine: onLine)
            let file = (command.arguments.last ?? "") + "/Contents/stray-\(recorder.commands.count)"
            try Data().write(to: URL(fileURLWithPath: file))
            return ProcessOutcome(exitCode: 1, output: "x: a sealed resource is missing or invalid\nfile added: \(file)")
        }
    }
}
