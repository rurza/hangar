import Foundation
import HangarCore
import Testing

@testable import HangarWorker

@Suite(.timeLimit(.minutes(1))) struct ArchiveBundleIDsTests {
    static let developerDir = "/Applications/Xcode-27.2.app/Contents/Developer"
    static let action = WorkflowAction(scheme: "Shape", platform: .iOS, export: .appStoreConnect)
    static let projectWorkflow = Workflow(project: "Shape.xcodeproj", xcode: "27.2", actions: [action])

    /// A new checkout holding a copy of `Fixtures/ArchiveShape`.
    static func checkout() throws -> String {
        let source = try #require(
            Bundle.module.url(forResource: "ArchiveShape", withExtension: nil, subdirectory: "Fixtures"))
        let checkout = TestScratch.directory("archive-shape")
        try FileManager.default.createDirectory(
            at: checkout.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: source, to: checkout)
        return checkout.path
    }

    /// One `xcodebuild -showBuildSettings -json` entry.
    static func entry(_ target: String, _ productType: String, _ bundleID: String) -> String {
        """
        {"action":"build","target":"\(target)","buildSettings":{"PRODUCT_TYPE":"com.apple.product-type.\(productType)",\
        "PRODUCT_BUNDLE_IDENTIFIER":"\(bundleID)"}}
        """
    }

    static func isSettings(_ command: ProcessCommand, project: String? = nil) -> Bool {
        guard command.arguments.first == "-showBuildSettings" else { return false }
        guard let project else { return true }
        return command.arguments.firstIndex(of: "-project").map { command.arguments[$0 + 1].hasSuffix(project) }
            ?? false
    }

    /// Settings for the ArchiveShape fixture: each project's call answers for every target of that project, including
    /// `Unrelated`, which `list` must never ask about.
    static func shapeRunner() -> RecordingProcessRunner {
        let runner = RecordingProcessRunner()
        scriptShapeSettings(runner)
        return runner
    }

    /// `shapeRunner()`'s answers, scripted into `runner`.
    static func scriptShapeSettings(_ runner: RecordingProcessRunner) {
        runner.script(
            { isSettings($0, project: "/Shape.xcodeproj") },
            lines: [
                "["
                    + [
                        entry("Shape", "application", "com.acme.shape"),
                        entry("Shape Dock", "application", "com.acme.shape-Dock"),
                        entry("Shape Widget", "application", "com.acme.shape.widget"),
                        entry("ShapeKit", "framework", "com.acme.shapekit"),
                        entry("Unrelated", "application", "com.acme.unrelated"),
                    ].joined(separator: ",") + "]"
            ])
        runner.script(
            { isSettings($0, project: "/Kit.xcodeproj") },
            lines: ["[" + entry("KitHelper", "xpc-service", "com.acme.shape.kithelper") + "]"])
    }

    static func list(
        _ workflow: Workflow = projectWorkflow, action: WorkflowAction = action, checkout: String,
        runner: RecordingProcessRunner
    ) async throws -> Result<[String], ArchiveBundleIDs.ListingFailure> {
        try await ArchiveBundleIDs.list(
            workflow: workflow, action: action, repository: checkout, developerDir: developerDir,
            environment: ["PATH": "/usr/bin:/bin"], runner: runner)
    }

    @Test func theSchemeNamesItsArchiveTargetsAndConfiguration() throws {
        let checkout = try Self.checkout()
        let scheme = try #require(
            try XcodeScheme.find(named: "Shape", workflow: Self.projectWorkflow, repository: checkout))
        #expect(scheme.archiveConfiguration == "Release")
        #expect(scheme.targets.map(\.name) == ["Shape"])
        #expect(scheme.targets.first?.project == checkout + "/Shape.xcodeproj")
        #expect(scheme.targets.first?.blueprintID == "AA00000000000000000000A1")

        let workspace = Workflow(workspace: "Shape.xcworkspace", xcode: "27.2", actions: [Self.action])
        #expect(try XcodeScheme.find(named: "Shape", workflow: workspace, repository: checkout) == scheme)

        #expect(try XcodeScheme.find(named: "Missing", workflow: Self.projectWorkflow, repository: checkout) == nil)
        #expect(try XcodeScheme.find(named: "Missing", workflow: workspace, repository: checkout) == nil)
    }

    @Test func aUserSchemeIsFoundWhenNoSharedOneExists() throws {
        let checkout = try Self.checkout()
        let project = checkout + "/Shape.xcodeproj"
        let user = project + "/xcuserdata/adam.xcuserdatad/xcschemes"
        try FileManager.default.createDirectory(atPath: user, withIntermediateDirectories: true)
        try FileManager.default.moveItem(
            atPath: project + "/xcshareddata/xcschemes/Shape.xcscheme", toPath: user + "/Shape.xcscheme")
        let scheme = try #require(
            try XcodeScheme.find(named: "Shape", workflow: Self.projectWorkflow, repository: checkout))
        #expect(scheme.targets.map(\.name) == ["Shape"])
    }

    @Test func theClosureFollowsDependenciesAcrossProjectsButNotPackagesOrUnrelatedTargets() throws {
        let checkout = try Self.checkout()
        let scheme = try #require(
            try XcodeScheme.find(named: "Shape", workflow: Self.projectWorkflow, repository: checkout))
        let closure = try ProjectGraph.closure(of: scheme.targets, repository: checkout)
        #expect(closure.map(\.name).sorted() == ["KitHelper", "Shape", "Shape Dock", "Shape Widget", "ShapeKit"])
        #expect(closure.first { $0.name == "KitHelper" }?.project == checkout + "/Kit/Kit.xcodeproj")
    }

    @Test func aProjectReferenceOutsideTheCheckoutIsSkipped() throws {
        let checkout = try Self.checkout()
        let pbxproj = checkout + "/Shape.xcodeproj/project.pbxproj"
        let text = try String(contentsOfFile: pbxproj, encoding: .utf8)
        try text.replacingOccurrences(of: "path = Kit.xcodeproj;", with: "path = ../../Elsewhere/Kit.xcodeproj;")
            .write(toFile: pbxproj, atomically: true, encoding: .utf8)

        let scheme = try #require(
            try XcodeScheme.find(named: "Shape", workflow: Self.projectWorkflow, repository: checkout))
        let graph = try ProjectGraph.load(checkout + "/Shape.xcodeproj")
        let direct = graph.resolvedDependencies(of: "AA00000000000000000000A1")
        #expect(direct.targets.map(\.name) == ["Shape Dock", "Shape Widget", "KitHelper"])
        let closure = try ProjectGraph.closure(of: scheme.targets, repository: checkout)
        #expect(closure.map(\.name).sorted() == ["Shape", "Shape Dock", "Shape Widget", "ShapeKit"])
    }

    @Test func theListingNamesTheDependenciesItLeftOut() async throws {
        let checkout = try Self.checkout()
        let pbxproj = checkout + "/Shape.xcodeproj/project.pbxproj"
        let text = try String(contentsOfFile: pbxproj, encoding: .utf8)
        try text.replacingOccurrences(of: "path = Kit.xcodeproj;", with: "path = ../../Elsewhere/Kit.xcodeproj;")
            .write(toFile: pbxproj, atomically: true, encoding: .utf8)

        var skipped: [String] = []
        let listed = try await ArchiveBundleIDs.list(
            workflow: Self.projectWorkflow, action: Self.action, repository: checkout, developerDir: Self.developerDir,
            environment: [:], runner: Self.shapeRunner(), skipped: &skipped)
        #expect(listed == .success(["com.acme.shape", "com.acme.shape-Dock", "com.acme.shape.widget"]))
        #expect(skipped.count == 1)
        #expect(skipped.first?.hasPrefix("KitHelper: ") == true)
        #expect(skipped.first?.hasSuffix("is outside the checkout") == true)
    }

    @Test func aProjectReferenceWithAnotherSourceTreeIsSkippedWithAReason() throws {
        let checkout = try Self.checkout()
        let pbxproj = checkout + "/Shape.xcodeproj/project.pbxproj"
        let text = try String(contentsOfFile: pbxproj, encoding: .utf8)
        try text.replacingOccurrences(
            of: "path = Kit.xcodeproj; sourceTree = \"<group>\";",
            with: "path = Kit.xcodeproj; sourceTree = BUILT_PRODUCTS_DIR;"
        ).write(toFile: pbxproj, atomically: true, encoding: .utf8)

        let graph = try ProjectGraph.load(checkout + "/Shape.xcodeproj")
        let direct = graph.resolvedDependencies(of: "AA00000000000000000000A1")
        #expect(direct.targets.map(\.name) == ["Shape Dock", "Shape Widget"])
        #expect(direct.skipped.count == 1)
        #expect(direct.skipped.first?.contains("KitHelper") == true)
    }

    @Test func theSettingsCommandAsksForEveryTargetOfAProjectAtOnce() {
        let command = ArchiveBundleIDs.settingsCommand(
            project: "/repo/Shape.xcodeproj", targets: ["Shape", "Shape Dock"], configuration: "Release",
            developerDir: Self.developerDir, environment: ["PATH": "/usr/bin:/bin"])
        #expect(command.executable == "/usr/bin/xcodebuild")
        #expect(
            command.arguments == [
                "-showBuildSettings", "-json", "-project", "/repo/Shape.xcodeproj", "-target", "Shape", "-target",
                "Shape Dock", "-configuration", "Release", "-disableAutomaticPackageResolution",
            ])
        #expect(command.environment["DEVELOPER_DIR"] == Self.developerDir)
        #expect(command.environment["PATH"] == "/usr/bin:/bin")
        // Warnings on standard error would break the JSON.
        #expect(command.discardsStandardError)
    }

    @Test func aNepTunesShapedArchiveListsItsEmbeddedHelpers() async throws {
        let checkout = try Self.checkout()
        let runner = Self.shapeRunner()
        let listed = try await Self.list(checkout: checkout, runner: runner)
        #expect(
            listed == .success([
                "com.acme.shape", "com.acme.shape-Dock", "com.acme.shape.kithelper", "com.acme.shape.widget",
            ]))
        let settings = runner.commands.filter { Self.isSettings($0) }
        #expect(settings.count == 2)
        #expect(!settings.contains { $0.arguments.contains("Unrelated") })
        #expect(settings.allSatisfy { $0.arguments.contains("Release") })

        let workspace = Workflow(workspace: "Shape.xcworkspace", xcode: "27.2", actions: [Self.action])
        #expect(try await Self.list(workspace, checkout: checkout, runner: Self.shapeRunner()) == listed)
    }

    @Test func onlySignedValidIDsCountDeduplicatedAndSorted() throws {
        let json = Data(
            ("["
                + [
                    Self.entry("Zed", "app-extension", "com.acme.zed"),
                    Self.entry("Zed", "app-extension", "com.acme.zed"),
                    Self.entry("Watch", "application.watchapp2", "com.acme.watch"),
                    Self.entry("Future", "app-extension.something-new", "com.acme.future"),
                    Self.entry("Unset", "app-extension", "$(UNSET).ext"),
                    Self.entry("Static", "library.static", "com.acme.static"),
                    Self.entry("Bundle", "bundle", "com.acme.bundle"),
                    Self.entry("Tool", "tool", "com.acme.tool"),
                    #"{"target":"Aggregate","buildSettings":{}}"#,
                ].joined(separator: ",") + "]").utf8)
        let settings = try #require(ArchiveBundleIDs.parseSettings(json))
        #expect(settings.count == 8)
        #expect(
            ArchiveBundleIDs.signedBundleIDs(settings)
                == ["com.acme.future", "com.acme.watch", "com.acme.zed"])
        #expect(ArchiveBundleIDs.parseSettings(Data("not json".utf8)) == nil)
        #expect(ArchiveBundleIDs.isSigned(productType: "com.apple.product-type.xpc-service"))
        #expect(!ArchiveBundleIDs.isSigned(productType: "com.apple.product-type.framework"))
    }

    @Test func aFailedMultiTargetCallIsRetriedPerTarget() async throws {
        let checkout = try Self.checkout()
        let runner = RecordingProcessRunner()
        runner.script(
            { Self.isSettings($0) && $0.arguments.filter { $0 == "-target" }.count > 1 }, lines: [], exitCode: 65)
        for (target, type, id) in [
            ("Shape", "application", "com.acme.shape"), ("Shape Dock", "application", "com.acme.shape-Dock"),
            ("Shape Widget", "application", "com.acme.shape.widget"), ("ShapeKit", "framework", "com.acme.shapekit"),
            ("KitHelper", "xpc-service", "com.acme.shape.kithelper"),
        ] {
            runner.script(
                { Self.isSettings($0) && $0.arguments.contains(target) },
                lines: ["[" + Self.entry(target, type, id) + "]"])
        }
        let listed = try await Self.list(checkout: checkout, runner: runner)
        #expect(
            listed == .success([
                "com.acme.shape", "com.acme.shape-Dock", "com.acme.shape.kithelper", "com.acme.shape.widget",
            ]))
        // One multi-target call for Shape.xcodeproj, its four retries, and the single-target call for Kit.
        #expect(runner.commands.count == 6)
    }

    /// Throws `error` for every command, as `LiveProcessRunner` does when xcodebuild cannot be started.
    struct ThrowingRunner: ProcessRunner {
        var error: any Error
        func run(_ command: ProcessCommand, onLine: @escaping @Sendable (String) -> Void) async throws
            -> ProcessOutcome
        { throw error }
    }

    @Test func xcodebuildThatCannotStartFallsBackButCancellationEndsTheListing() async throws {
        let checkout = try Self.checkout()
        let launch = CocoaError(.fileNoSuchFile)
        let listed = try await ArchiveBundleIDs.list(
            workflow: Self.projectWorkflow, action: Self.action, repository: checkout, developerDir: Self.developerDir,
            environment: [:], runner: ThrowingRunner(error: launch))
        let reason = "could not run xcodebuild -showBuildSettings: \(launch.localizedDescription)"
        #expect(listed == .failure(.init(reason: reason)))

        await #expect(throws: CancellationError.self) {
            try await ArchiveBundleIDs.list(
                workflow: Self.projectWorkflow, action: Self.action, repository: checkout,
                developerDir: Self.developerDir, environment: [:], runner: ThrowingRunner(error: CancellationError()))
        }
    }

    @Test func failuresFallBackAndTooManyThrows() async throws {
        let checkout = try Self.checkout()

        let failing = RecordingProcessRunner()
        failing.script({ Self.isSettings($0) }, lines: ["error: boom"], exitCode: 65)
        let failed = try await Self.list(checkout: checkout, runner: failing)
        #expect(failed == .failure(.init(reason: "xcodebuild -showBuildSettings exited with status 65")))

        let demo = WorkflowAction(scheme: "Demo", platform: .iOS, export: .appStoreConnect)
        let noScheme = try await Self.list(action: demo, checkout: checkout, runner: Self.shapeRunner())
        #expect(noScheme == .failure(.init(reason: "the scheme Demo has no scheme file")))

        let noContainer = Workflow(xcode: "27.2", actions: [Self.action])
        let unnamed = try await Self.list(noContainer, checkout: checkout, runner: Self.shapeRunner())
        #expect(unnamed == .failure(.init(reason: "the workflow names no project or workspace")))

        let nothing = RecordingProcessRunner()
        nothing.script({ Self.isSettings($0) }, lines: ["[]"])
        let empty = try await Self.list(checkout: checkout, runner: nothing)
        #expect(empty == .failure(.init(reason: "Xcode listed no signed bundle")))

        let unreadable = try Self.checkout()
        try "garbage {".write(
            toFile: unreadable + "/Kit/Kit.xcodeproj/project.pbxproj", atomically: true, encoding: .utf8)
        let broken = try await Self.list(checkout: unreadable, runner: Self.shapeRunner())
        guard case .failure(let failure) = broken else {
            Issue.record("expected a failure, got \(broken)")
            return
        }
        #expect(failure.reason.contains("Kit.xcodeproj"))

        let (fitting, fittingRunner) = try Self.extensionsProject(count: 63)
        let fits = try await Self.list(checkout: fitting, runner: fittingRunner)
        #expect((try? fits.get())?.count == 64)

        let (tooMany, tooManyRunner) = try Self.extensionsProject(count: 64)
        await #expect(throws: ArchiveBundleIDs.TooManyBundleIDs(count: 65)) {
            try await Self.list(checkout: tooMany, runner: tooManyRunner)
        }
        #expect(
            ArchiveBundleIDs.TooManyBundleIDs(count: 65).description
                == "this archive signs 65 bundle IDs; Hangar provides development profiles for at most 64")
    }

    /// A checkout whose scheme `Shape` archives an app that depends on `count` app extensions, each a target of the
    /// project, with settings scripted to match: `count + 1` signed bundle IDs.
    static func extensionsProject(
        count: Int, in checkout: String = TestScratch.directory("extensions").path,
        runner: RecordingProcessRunner = RecordingProcessRunner()
    ) throws -> (checkout: String, runner: RecordingProcessRunner) {
        let project = checkout + "/Shape.xcodeproj"
        let schemes = project + "/xcshareddata/xcschemes"
        try FileManager.default.createDirectory(atPath: schemes, withIntermediateDirectories: true)

        func id(_ number: Int) -> String { String(format: "CC%022X", number) }
        let extensions = (1...count).map { (id: id(0x1000 + $0), dependency: id(0x2000 + $0), name: "Extension \($0)") }
        var objects: [String: Any] = [
            id(1): ["isa": "PBXProject", "mainGroup": id(2), "targets": [id(3)] + extensions.map(\.id)],
            id(2): ["isa": "PBXGroup", "children": [String](), "sourceTree": "<group>"],
            id(3): [
                "isa": "PBXNativeTarget", "name": "Shape", "productType": "com.apple.product-type.application",
                "dependencies": extensions.map(\.dependency),
            ],
        ]
        for item in extensions {
            objects[item.id] = [
                "isa": "PBXNativeTarget", "name": item.name, "dependencies": [String](),
                "productType": "com.apple.product-type.app-extension",
            ]
            objects[item.dependency] = ["isa": "PBXTargetDependency", "target": item.id]
        }
        let plist: [String: Any] = [
            "archiveVersion": "1", "objectVersion": "77", "objects": objects, "rootObject": id(1),
        ]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: URL(fileURLWithPath: project + "/project.pbxproj"))
        try """
        <?xml version="1.0" encoding="UTF-8"?>
        <Scheme version = "1.7">
           <BuildAction>
              <BuildActionEntries>
                 <BuildActionEntry buildForArchiving = "YES">
                    <BuildableReference BlueprintIdentifier = "\(id(3))" BlueprintName = "Shape"
                       ReferencedContainer = "container:Shape.xcodeproj">
                    </BuildableReference>
                 </BuildActionEntry>
              </BuildActionEntries>
           </BuildAction>
           <ArchiveAction buildConfiguration = "Release"></ArchiveAction>
        </Scheme>
        """.write(toFile: schemes + "/Shape.xcscheme", atomically: true, encoding: .utf8)

        let entries =
            [entry("Shape", "application", "com.acme.shape")]
            + (1...count).map { entry("Extension \($0)", "app-extension", "com.acme.shape.extension\($0)") }
        runner.script({ isSettings($0) }, lines: ["[" + entries.joined(separator: ",") + "]"])
        return (checkout, runner)
    }
}
