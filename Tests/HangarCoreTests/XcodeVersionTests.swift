import Testing
@testable import HangarCore

struct XcodeVersionTests {
    @Test func prefixMatchIsComponentWise() {
        #expect(XcodeVersion.matches(requested: "27.2", installed: "27.2"))
        #expect(XcodeVersion.matches(requested: "27.2", installed: "27.2.1"))
        #expect(XcodeVersion.matches(requested: "27", installed: "27.2.1"))
        #expect(!XcodeVersion.matches(requested: "27.2", installed: "27.20"))
        #expect(!XcodeVersion.matches(requested: "27.2.1", installed: "27.2"))
    }

    /// The rule everything that chooses an Xcode follows: the highest match, else the nearest newer, never an older one.
    @Test(arguments: [
        // An exact (prefix) match wins, the highest of them, whatever else is there.
        ("27.2", ["27.2", "27.3"], "27.2"),
        ("27.2", ["27.2", "27.10", "27.2.1", "26.4"], "27.2.1"),
        ("27", ["27.2", "27.10", "28.0"], "27.10"),
        // Without one, the lowest newer version, in the same major before the next.
        ("27.2", ["28.0", "27.10", "27.3", "27.1"], "27.3"),
        ("27.4", ["27.3", "28.0", "28.1"], "28.0"),
        ("26", ["25.4", "27.2"], "27.2"),
        // Never an older one. "27.2.0" is 27.2, not newer than it.
        ("27.2", ["27.1", "26.4"], nil),
        ("27.2.1", ["27.2"], nil),
        ("27.2.0", ["27.2"], "27.2"),
        // Text that is not a version matches nothing newer.
        ("latest", ["27.2"], nil),
        ("27.2", [], nil),
    ] as [(String, [String], String?)])
    func picksTheHighestMatchElseTheNearestNewer(requested: String, available: [String], expected: String?) {
        #expect(XcodeVersion.pick(available, requested: requested) == expected)
        #expect(XcodeVersion.pick(available.reversed(), requested: requested) == expected)
    }

    /// Two builds of one version (a beta, then the release): the one listed first, which callers list newest first.
    @Test func theFirstOfTwoBuildsOfOneVersionWins() {
        let builds = [
            InstalledXcode(version: "27.3", build: "17D50", path: "/new"), InstalledXcode(version: "27.3", build: "17D5", path: "/old"),
        ]
        #expect(XcodeVersion.pick(builds, requested: "27.3")?.path == "/new")
        #expect(XcodeVersion.pick(builds, requested: "27.2")?.path == "/new")
    }
}
