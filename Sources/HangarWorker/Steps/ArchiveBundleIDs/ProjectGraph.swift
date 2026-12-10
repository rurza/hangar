import Foundation

/// The targets of one `.xcodeproj` and their direct dependencies, read from its `project.pbxproj`.
///
/// The file is OpenStep text, which `PropertyListSerialization` reads as it does `plutil -convert json`, without
/// starting a process.
struct ProjectGraph {
    /// Absolute path of the `.xcodeproj`.
    let path: String
    private let objects: [String: [String: Any]]
    private let rootObject: String
    /// Each group's or file reference's group, for `<group>` paths.
    private let parents: [String: String]

    struct Unreadable: Error, CustomStringConvertible {
        var project: String
        var description: String { "could not read \(project)" }
    }

    static func load(_ projectPath: String) throws -> ProjectGraph {
        let path = ProjectPaths.normalized(projectPath)
        let file = path + "/project.pbxproj"
        guard let data = FileManager.default.contents(atPath: file),
            let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
            let objects = plist["objects"] as? [String: Any],
            let rootObject = plist["rootObject"] as? String
        else { throw Unreadable(project: path) }
        let typed = objects.compactMapValues { $0 as? [String: Any] }
        var parents: [String: String] = [:]
        for (id, object) in typed {
            for child in object["children"] as? [String] ?? [] { parents[child] = id }
        }
        return ProjectGraph(path: path, objects: typed, rootObject: rootObject, parents: parents)
    }

    /// The direct dependencies of the target `blueprintID`; see `resolvedDependencies(of:)`.
    func dependencies(of blueprintID: String) -> [TargetReference] {
        resolvedDependencies(of: blueprintID).targets
    }

    /// The direct dependencies of the target `blueprintID`: targets of this project, and targets of another
    /// `.xcodeproj` that a file reference names through its `<group>` chain or `SOURCE_ROOT`. Swift package products
    /// are left out; a dependency whose project cannot be located is left out too, and named in `skipped`.
    /// Whether another project lies inside the checkout is the closure's business, not this one's.
    func resolvedDependencies(of blueprintID: String) -> (targets: [TargetReference], skipped: [String]) {
        var targets: [TargetReference] = []
        var skipped: [String] = []
        for dependencyID in objects[blueprintID]?["dependencies"] as? [String] ?? [] {
            guard let dependency = objects[dependencyID] else { continue }
            if let target = dependency["target"] as? String {
                targets.append(TargetReference(project: path, blueprintID: target, name: name(of: target)))
                continue
            }
            guard let proxyID = dependency["targetProxy"] as? String, let proxy = objects[proxyID],
                "\(proxy["proxyType"] ?? "")" == "1",
                let remote = proxy["remoteGlobalIDString"] as? String,
                let portal = proxy["containerPortal"] as? String
            else { continue }  // A package product (`productRef`) or something that is no target.
            let remoteName = proxy["remoteInfo"] as? String ?? dependency["name"] as? String ?? remote
            if portal == rootObject {
                targets.append(TargetReference(project: path, blueprintID: remote, name: name(of: remote)))
            } else if let project = location(of: portal), project.hasSuffix(".xcodeproj") {
                targets.append(TargetReference(project: project, blueprintID: remote, name: remoteName))
            } else {
                skipped.append("\(remoteName): its project is not a file Hangar can locate in the checkout")
            }
        }
        return (targets, skipped)
    }

    private func name(of target: String) -> String {
        objects[target]?["name"] as? String ?? target
    }

    private var sourceRoot: String {
        let folder = (path as NSString).deletingLastPathComponent
        let projectDir = objects[rootObject]?["projectDirPath"] as? String ?? ""
        return ProjectPaths.normalized(projectDir.isEmpty ? folder : folder + "/" + projectDir)
    }

    /// The absolute path of a group or file reference, through `<group>` parents up to the main group, or from
    /// `SOURCE_ROOT`; nil for any other source tree or a group outside the main group's tree.
    private func location(of id: String, depth: Int = 0) -> String? {
        guard depth < 64, let object = objects[id] else { return nil }
        let path = object["path"] as? String ?? ""
        switch object["sourceTree"] as? String {
        case "SOURCE_ROOT":
            return ProjectPaths.normalized(sourceRoot + "/" + path)
        case "<group>":
            if id == objects[rootObject]?["mainGroup"] as? String {
                return ProjectPaths.normalized(sourceRoot + "/" + path)
            }
            guard let parent = parents[id], let base = location(of: parent, depth: depth + 1) else { return nil }
            return ProjectPaths.normalized(base + "/" + path)
        default:
            return nil
        }
    }

    /// Every target `roots` need to build: the roots and their dependencies, breadth first, each once (a cycle
    /// ends). Each project is read once. A target of a project outside `repository` is left out.
    static func closure(of roots: [TargetReference], repository: String) throws -> [TargetReference] {
        var skipped: [String] = []
        return try closure(of: roots, repository: repository, skipped: &skipped)
    }

    static func closure(
        of roots: [TargetReference], repository: String, skipped: inout [String]
    ) throws -> [TargetReference] {
        var graphs: [String: ProjectGraph] = [:]
        var visited = Set<[String]>()
        var queue = roots[...]
        var result: [TargetReference] = []
        while let target = queue.popFirst() {
            guard visited.insert([target.project, target.blueprintID]).inserted else { continue }
            guard ProjectPaths.isInside(target.project, repository) else {
                skipped.append("\(target.name): \(target.project) is outside the checkout")
                continue
            }
            let graph: ProjectGraph
            if let loaded = graphs[target.project] {
                graph = loaded
            } else {
                graph = try load(target.project)
                graphs[target.project] = graph
            }
            result.append(target)
            let direct = graph.resolvedDependencies(of: target.blueprintID)
            skipped += direct.skipped
            queue.append(contentsOf: direct.targets)
        }
        return result
    }
}
