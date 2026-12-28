public enum XcodeVersion {
    /// Component-wise prefix match: "27.2" matches "27.2" and "27.2.1", not "27.20".
    public static func matches(requested: String, installed: String) -> Bool {
        let wanted = requested.split(separator: ".", omittingEmptySubsequences: false)
        let have = installed.split(separator: ".", omittingEmptySubsequences: false)
        guard !wanted.isEmpty, wanted.count <= have.count else { return false }
        return zip(wanted, have).allSatisfy { $0 == $1 }
    }

    /// What a request gets out of `available`, everywhere Hangar chooses an Xcode (the scheduler, a VM job's image,
    /// a local build, an export, the disk sweep): the highest version matching it; without one, the nearest newer
    /// version, so a job is not stranded once an update replaced the version it names. The next major counts only when
    /// this one has nothing newer: every Mac moves on in the end, and a build that says so beats one that never runs.
    /// Never an older version. Of two equal versions the first listed wins, so list the newest build first.
    public static func pick<Item>(_ available: [Item], requested: String, version: (Item) -> String) -> Item? {
        let matching = available.filter { matches(requested: requested, installed: version($0)) }
        if var best = matching.first {
            for item in matching.dropFirst() where isOlder(version(best), than: version(item)) { best = item }
            return best
        }
        guard isVersion(requested) else { return nil }
        let newer = available.filter { !isOlder(version($0), than: requested) }
        guard var nearest = newer.first else { return nil }
        for item in newer.dropFirst() where isOlder(version(item), than: version(nearest)) { nearest = item }
        return nearest
    }

    public static func pick(_ available: [InstalledXcode], requested: String) -> InstalledXcode? {
        pick(available, requested: requested, version: \.version)
    }

    public static func pick(_ available: [String], requested: String) -> String? {
        pick(available, requested: requested, version: { $0 })
    }

    /// "workflow asks for Xcode 27.2; built with 27.3", for a job whose Xcode is not the one asked for; nil when it is.
    public static func fallbackNote(requested: String, used: String) -> String? {
        matches(requested: requested, installed: used) ? nil : "workflow asks for Xcode \(requested); built with \(used)"
    }

    /// Numbers with dots between them, and nothing else.
    public static func isVersion(_ text: String) -> Bool {
        text.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { Int($0) != nil }
    }

    /// By number, with missing parts as zeros: "27.2" and "27.2.0" are the same version.
    public static func isOlder(_ version: String, than other: String) -> Bool {
        var left = components(version), right = components(other)
        let count = max(left.count, right.count)
        left += Array(repeating: 0, count: count - left.count)
        right += Array(repeating: 0, count: count - right.count)
        return left.lexicographicallyPrecedes(right)
    }

    /// "27.2.1" → [27, 2, 1], for ordering versions.
    public static func components(_ version: String) -> [Int] {
        version.split(separator: ".").map { Int($0) ?? 0 }
    }
}
