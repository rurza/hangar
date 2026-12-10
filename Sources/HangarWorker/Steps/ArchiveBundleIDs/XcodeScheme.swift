import Foundation
import HangarCore

/// One target of a project, as a scheme or a target dependency names it.
struct TargetReference: Hashable, Sendable {
    /// Absolute path of the `.xcodeproj`.
    var project: String
    var blueprintID: String
    var name: String
}

/// What an archive builds, read from the scheme's `.xcscheme` file: its `buildForArchiving` entries (their
/// dependencies are not in it) and the archive's build configuration.
struct XcodeScheme: Equatable, Sendable {
    var archiveConfiguration: String
    var targets: [TargetReference]

    /// The scheme `named` of the workflow's project or workspace in the checkout at `repository`: shared first, then
    /// any user's; for a workspace, its own folders first, then those of each project it lists. Nil when there is no
    /// scheme file (a scheme Xcode creates on its own has none) or the workflow names no project or workspace.
    static func find(named name: String, workflow: Workflow, repository: String) throws -> XcodeScheme? {
        guard !name.isEmpty, !name.contains("/") else { return nil }
        let containers: [String]
        if let project = workflow.project {
            containers = [ProjectPaths.normalized(repository + "/" + project)]
        } else if let workspace = workflow.workspace {
            let path = ProjectPaths.normalized(repository + "/" + workspace)
            containers = [path] + (try WorkspaceContents.projects(of: path))
        } else {
            return nil
        }
        for container in containers {
            if let file = schemeFile(named: name, in: container) {
                return try read(file, container: container)
            }
        }
        return nil
    }

    private static func schemeFile(named name: String, in container: String) -> String? {
        let fileManager = FileManager.default
        let shared = container + "/xcshareddata/xcschemes/\(name).xcscheme"
        if fileManager.fileExists(atPath: shared) { return shared }
        let users = container + "/xcuserdata"
        for user in ((try? fileManager.contentsOfDirectory(atPath: users)) ?? []).sorted()
        where user.hasSuffix(".xcuserdatad") {
            let file = users + "/\(user)/xcschemes/\(name).xcscheme"
            if fileManager.fileExists(atPath: file) { return file }
        }
        return nil
    }

    /// `container` is the project or workspace holding the file; its folder is what `container:` paths start from.
    static func read(_ file: String, container: String) throws -> XcodeScheme {
        let data = try Data(contentsOf: URL(fileURLWithPath: file))
        let reader = SchemeReader()
        let parser = XMLParser(data: data)
        parser.delegate = reader
        guard parser.parse() else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: file])
        }
        let folder = (container as NSString).deletingLastPathComponent
        var seen = Set<TargetReference>()
        let targets = reader.archived.compactMap { entry -> TargetReference? in
            guard entry.container.hasPrefix("container:") else { return nil }
            let project = ProjectPaths.normalized(folder + "/" + entry.container.dropFirst("container:".count))
            let target = TargetReference(project: project, blueprintID: entry.blueprintID, name: entry.name)
            return seen.insert(target).inserted ? target : nil
        }
        return XcodeScheme(archiveConfiguration: reader.archiveConfiguration ?? "Release", targets: targets)
    }
}

/// Reads a scheme's `BuildActionEntry`s built for archiving and its `ArchiveAction`'s configuration.
private final class SchemeReader: NSObject, XMLParserDelegate {
    struct Entry {
        var blueprintID: String
        var name: String
        var container: String
    }

    var archived: [Entry] = []
    var archiveConfiguration: String?
    private var inArchivedEntry = false

    func parser(
        _ parser: XMLParser, didStartElement element: String, namespaceURI: String?, qualifiedName: String?,
        attributes: [String: String] = [:]
    ) {
        switch element {
        case "BuildActionEntry":
            inArchivedEntry = attributes["buildForArchiving"] == "YES"
        case "BuildableReference" where inArchivedEntry:
            guard let id = attributes["BlueprintIdentifier"], let container = attributes["ReferencedContainer"] else {
                return
            }
            archived.append(Entry(blueprintID: id, name: attributes["BlueprintName"] ?? id, container: container))
        case "ArchiveAction":
            archiveConfiguration = attributes["buildConfiguration"].flatMap { $0.isEmpty ? nil : $0 }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
        if element == "BuildActionEntry" { inArchivedEntry = false }
    }
}

/// The projects a workspace's `contents.xcworkspacedata` lists, as absolute paths.
enum WorkspaceContents {
    static func projects(of workspace: String) throws -> [String] {
        let file = workspace + "/contents.xcworkspacedata"
        guard FileManager.default.fileExists(atPath: file) else { return [] }
        let reader = WorkspaceReader(folder: (workspace as NSString).deletingLastPathComponent)
        let parser = XMLParser(data: try Data(contentsOf: URL(fileURLWithPath: file)))
        parser.delegate = reader
        guard parser.parse() else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: file])
        }
        return reader.projects
    }
}

/// `FileRef`s and nested `Group`s: `group:` paths start from the enclosing group's, `container:` paths from the
/// workspace's folder, `absolute:` paths are what they say.
private final class WorkspaceReader: NSObject, XMLParserDelegate {
    private let folder: String
    private var groups: [String]
    var projects: [String] = []

    init(folder: String) {
        self.folder = folder
        groups = [folder]
    }

    private func resolve(_ location: String?) -> String? {
        guard let location, let colon = location.firstIndex(of: ":") else { return nil }
        let path = String(location[location.index(after: colon)...])
        switch location[..<colon] {
        case "group": return ProjectPaths.normalized(groups[groups.count - 1] + "/" + path)
        case "container": return ProjectPaths.normalized(folder + "/" + path)
        case "absolute": return ProjectPaths.normalized(path)
        default: return nil
        }
    }

    func parser(
        _ parser: XMLParser, didStartElement element: String, namespaceURI: String?, qualifiedName: String?,
        attributes: [String: String] = [:]
    ) {
        switch element {
        case "Group":
            groups.append(resolve(attributes["location"]) ?? groups[groups.count - 1])
        case "FileRef":
            if let path = resolve(attributes["location"]), path.hasSuffix(".xcodeproj") { projects.append(path) }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
        if element == "Group", groups.count > 1 { groups.removeLast() }
    }
}

enum ProjectPaths {
    /// `path` without `.` and `..` components or a trailing slash. Unlike `NSString.standardizingPath`, it never
    /// touches `/private` or symbolic links, so paths built from the same checkout path compare as strings.
    static func normalized(_ path: String) -> String {
        URL(fileURLWithPath: path).standardized.path
    }

    /// True when `path` is `directory` itself or inside it (both normalized).
    static func isInside(_ path: String, _ directory: String) -> Bool {
        let directory = normalized(directory)
        return path == directory || path.hasPrefix(directory.hasSuffix("/") ? directory : directory + "/")
    }
}
