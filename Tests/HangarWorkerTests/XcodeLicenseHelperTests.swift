import Foundation
import Testing

@testable import HangarWorker

/// The root script that records Xcode's license, run as it is installed but on a Mac made of temporary directories.
@Suite(.timeLimit(.minutes(1))) struct XcodeLicenseHelperTests {
    final class FakeMac {
        let root = NSTemporaryDirectory() + "hangar license " + UUID().uuidString
        var applications: String { root + "/Applications" }
        var preferences: String { root + "/Preferences/com.apple.dt.Xcode.plist" }

        init() throws {
            for directory in ["Applications", "Preferences", "Support"] {
                try FileManager.default.createDirectory(atPath: root + "/" + directory, withIntermediateDirectories: true)
            }
        }

        deinit { try? FileManager.default.removeItem(atPath: root) }

        static func write(_ plist: [String: Any], to path: String) throws {
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: URL(fileURLWithPath: path))
        }

        @discardableResult
        func xcode(_ version: Any, _ id: Any, _ type: Any = "GM", at path: String = "Applications/Xcode.app") throws -> String {
            let app = root + "/" + path
            try FileManager.default.createDirectory(atPath: app + "/Contents/Resources", withIntermediateDirectories: true)
            try Self.write(["CFBundleShortVersionString": version], to: app + "/Contents/Info.plist")
            try Self.write(["licenseID": id, "licenseType": type], to: app + "/Contents/Resources/LicenseInfo.plist")
            return app
        }

        func record(_ plist: [String: Any]) throws { try Self.write(plist, to: preferences) }

        var recorded: [String: String]? {
            FileManager.default.contents(atPath: preferences).flatMap {
                (try? PropertyListSerialization.propertyList(from: $0, format: nil)) as? [String: String]
            }
        }

        /// What it logged; nothing may be left behind.
        func run() throws -> String {
            let paths = XcodeLicenseHelper.Paths(
                applications: applications, selection: root + "/selection", preferences: preferences, support: root + "/Support",
                logger: "/bin/echo")
            let file = root + "/helper.sh"
            try XcodeLicenseHelper.script(paths).write(toFile: file, atomically: true, encoding: .utf8)
            let process = Process(), pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = [file]
            process.standardOutput = pipe
            process.standardError = pipe
            try process.run()
            let output = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            #expect(try FileManager.default.contentsOfDirectory(atPath: root + "/Support") == [])
            return String(decoding: output, as: UTF8.self)
        }
    }

    static func gm(_ id: String, _ version: String) -> [String: String] {
        [
            "IDELastGMLicenseAgreedTo": id, "IDEXcodeVersionForAgreedToGMLicense": version,
            "IDELastPTRLicenseAgreedTo": id, "IDEXcodeVersionForAgreedToPTRLicense": version,
        ]
    }

    static func beta(_ id: String, _ version: String) -> [String: String] {
        ["IDELastBetaLicenseAgreedTo": id, "IDEXcodeVersionForAgreedToBetaLicense": version]
    }

    @Test func aNewLicenseIsRecordedOnceNextToEverythingElse() throws {
        let mac = try FakeMac()
        try mac.record(Self.gm("EA1990", "26.3").merging(["Other": "kept"]) { $1 })
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: mac.preferences)
        try mac.xcode("27.4", "EA2003")
        #expect(try mac.run() == "accepted the GM license EA2003 of Xcode 27.4 at \(mac.applications)/Xcode.app\n")
        #expect(mac.recorded == Self.gm("EA2003", "27.4").merging(["Other": "kept"]) { $1 })
        let mode = try FileManager.default.attributesOfItem(atPath: mac.preferences)[.posixPermissions] as? Int
        #expect(mode == 0o640)
        #expect(try mac.run() == "")
    }

    @Test func aBetaLicenseHasItsOwnKeys() throws {
        let mac = try FakeMac()
        try mac.xcode("27.4", "EA2003", "Beta")
        try mac.record([:])
        #expect(try mac.run().hasPrefix("accepted the Beta license EA2003"))
        #expect(mac.recorded == Self.beta("EA2003", "27.4"))
    }

    /// As `xcodebuild -license check` decides: the same license under either type, or a newer version of the same type.
    @Test(arguments: [
        gm("EA2003", "26.0"), beta("EA2003", "27.0"), gm("EA1990", "27.10"),
        ["IDELastPTRLicenseAgreedTo": "EA1990", "IDEXcodeVersionForAgreedToPTRLicense": "28.0"],
        // Of two Xcodes with one version, the newer license stays.
        gm("EA2010", "27.4"),
    ])
    func whatNeedsNothingIsLeftAlone(_ record: [String: String]) throws {
        let mac = try FakeMac()
        try mac.record(record)
        try mac.xcode("27.4", "EA2003")
        #expect(try mac.run() == "")
        #expect(mac.recorded == record)
    }

    @Test func everyXcodeTheWorkerFindsIsCoveredAndTheNewestVersionStays() throws {
        let mac = try FakeMac()
        try mac.record(Self.gm("EA1", "1.0"))
        try mac.xcode("28.0", "EA2100", at: "Applications/Xcode 28.0.0.app")
        try mac.xcode("27.4", "EA2003", at: "Applications/Xcode-27.4.app")
        let selected = try mac.xcode("28.1", "EA2200", "Beta", at: "Elsewhere/Beta.app")
        try FileManager.default.createSymbolicLink(
            atPath: mac.root + "/selection", withDestinationPath: selected + "/Contents/Developer")
        #expect(try mac.run().split(separator: "\n").count == 2)
        #expect(mac.recorded == Self.gm("EA2100", "28.0").merging(Self.beta("EA2200", "28.1")) { $1 })
        #expect(try mac.run() == "")
    }

    @Test(arguments: [
        ("27.4", "EA2003\nEA2004", "GM"), ("27.4", "EA2003'; touch /tmp/x; '", "GM"), ("27.4", "$(id)", "GM"), ("27.4", "EA123456789", "GM"),
        ("27.4", "EA2003", "PTR"), ("27.4", "EA2003", "GM Beta"), ("27.4\n99", "EA2003", "GM"), ("-1", "EA2003", "GM"),
        ("9999.0", "EA2003", "GM"), ("a[$(id)]", "EA2003", "GM"), ("", "EA2003", "GM"),
    ])
    func anythingUnexpectedInXcodeIsIgnored(version: String, id: String, type: String) throws {
        let mac = try FakeMac()
        try mac.record(Self.gm("EA1990", "26.3"))
        try mac.xcode(version, id, type)
        #expect(try mac.run() == "")
        #expect(mac.recorded == Self.gm("EA1990", "26.3"))
    }

    @Test func linksOtherTypesAndOddFilesInXcodeAreIgnored() throws {
        let files = FileManager.default
        let mac = try FakeMac()
        try mac.record(Self.gm("EA1990", "26.3"))
        try mac.xcode("27.4", 2003, at: "Applications/Xcode-number.app")
        let elsewhere = try mac.xcode("27.4", "EA2003", at: "Elsewhere/Real.app")
        try files.createSymbolicLink(atPath: mac.applications + "/Xcode-link.app", withDestinationPath: elsewhere)
        let license = "/Contents/Resources/LicenseInfo.plist"
        let linked = try mac.xcode("27.4", "EA2003", at: "Applications/Xcode-license.app")
        try files.removeItem(atPath: linked + license)
        try files.createSymbolicLink(atPath: linked + license, withDestinationPath: elsewhere + license)
        // Reading a pipe would never end.
        let pipe = try mac.xcode("27.4", "EA2003", at: "Applications/Xcode-pipe.app")
        try files.removeItem(atPath: pipe + license)
        #expect(mkfifo(pipe + license, 0o644) == 0)
        let huge = try mac.xcode("27.4", "EA2003", at: "Applications/Xcode-huge.app")
        try Self.FakeMac.write(["licenseID": "EA2003", "licenseType": "GM", "x": String(repeating: "x", count: 300_000)], to: huge + license)
        try mac.xcode("27.4", "EA2003", at: "Applications/Xcode\nforged line.app")
        #expect(try mac.run() == "")
        #expect(mac.recorded == Self.gm("EA1990", "26.3"))
    }

    @Test func anUnreadableRecordIsNeverReplaced() throws {
        let mac = try FakeMac()
        try Data("not a plist {".utf8).write(to: URL(fileURLWithPath: mac.preferences))
        try mac.xcode("27.4", "EA2003")
        #expect(try mac.run().contains("is unreadable"))
        #expect(FileManager.default.contents(atPath: mac.preferences) == Data("not a plist {".utf8))
    }

    @Test func onlyRootsOwnCurrentFilesCountAsInstalled() throws {
        let mac = try FakeMac()
        let script = mac.root + "/script", daemon = mac.root + "/daemon"
        func state(owner: Int = Int(getuid())) -> XcodeLicenseHelper.State {
            XcodeLicenseHelper.state(scriptPath: script, daemonPath: daemon, ownerID: owner)
        }
        #expect(state() == .missing)
        try XcodeLicenseHelper.script().write(toFile: script, atomically: true, encoding: .utf8)
        #expect(state() == .outdated)
        try XcodeLicenseHelper.daemonPlist.write(toFile: daemon, atomically: true, encoding: .utf8)
        #expect(state() == .installed)
        #expect(state(owner: Int(getuid()) + 1) == .outdated)
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: script)
        #expect(state() == .outdated)
        try "exit 0".write(toFile: script, atomically: true, encoding: .utf8)
        #expect(state() == .outdated)
    }
}
