import Foundation
import HangarAppStoreConnect
import HangarCore
import Logging

/// The development profiles a VM archive's guest signs with, so that no App Store Connect key enters the guest
/// (VM builds design, *Signing*; security review 2026-11-06, C1).
///
/// Which bundle IDs it answers for depends on the request. With a list (the IDs the archive signs, as Xcode resolved
/// them in the guest), it answers for each listed ID registered for the team on the archive's platform, except one
/// that belongs to another app: an ID is owned by the team's App Store Connect app whose bundle ID is its longest
/// match (`root`, `root.*`, `root-*`), and one another app owns is refused ("belongs to …"), so a parent app's build
/// (`com.acme`) cannot take a nested app's IDs (`com.acme.pro.*`). An ID no app's bundle ID matches is accepted (a
/// known residual: nothing records its owner). A listed ID that is not registered is missing ("not registered for this team — …"), except on macOS, where it is only a note:
/// an unregistered macOS helper may sign with the certificate alone. Without a list (an older worker, or a guest
/// that could not list them), it guesses: the app's App Store Connect bundle ID and every registered one of the
/// archive's platform that continues it (`root.*`, `root-*`). Bundle IDs compare without regard to case, as Apple's
/// do, but a listed ID's profile and any missing entry keep the spelling the guest listed.
///
/// For each of those, it finds an active development profile of the platform's type that holds Hangar's signing
/// certificate, and creates one only when there is none. It never reads or touches a distribution profile
/// (`ASCDevelopmentProfileType` has no such case) and logs every profile it creates. What it cannot provide is
/// listed as missing, with the reason. The optional development key then comes along for the guest's
/// `-allowProvisioningUpdates` when the whole request failed (no key, no certificate, App Store Connect
/// unreachable or refusing the key…), when the guess left anything missing, or, for a listed request, when a missing ID is one of the
/// app's own (`root`, `root.*`, `root-*`) and no listed ID was refused: listing a made-up ID of someone else's does
/// not summon it, and a refused ID cannot have Xcode create the profile the server just refused.
///
/// Requests for the same app, profile type and list share one lookup, so two VM slots never create two profiles at
/// once, and two different lists never share an answer.
public actor DevelopmentProfileService {
    /// A profile expiring sooner than this counts as missing: a long archive must not outlive it.
    static let minimumValidity: TimeInterval = 86_400

    let credentials: @Sendable () throws -> ASCCredentials?
    let developmentKey: @Sendable () throws -> AppStoreConnectKey?
    let identity: @Sendable () throws -> SigningIdentityInfo?
    /// Hangar's apps, which name an App Store Connect app's owner by Hangar's name for it.
    let knownApps: @Sendable () throws -> [App]
    let factory: @Sendable (ASCCredentials) -> any AppStoreConnectClient
    let now: @Sendable () -> Date
    /// Waits between the tries of a request App Store Connect did not answer, or refused the key for.
    let clock: any Clock<Duration>
    private let logger = Logger(label: "app.hangar.server.profiles")
    private var inFlight: [String: Task<JobProvisioning, Never>] = [:]

    init(
        credentials: @escaping @Sendable () throws -> ASCCredentials?,
        developmentKey: @escaping @Sendable () throws -> AppStoreConnectKey?,
        identity: @escaping @Sendable () throws -> SigningIdentityInfo?, knownApps: @escaping @Sendable () throws -> [App],
        factory: @escaping @Sendable (ASCCredentials) -> any AppStoreConnectClient, now: @escaping @Sendable () -> Date,
        clock: any Clock<Duration> = ContinuousClock()
    ) {
        self.credentials = credentials
        self.developmentKey = developmentKey
        self.identity = identity
        self.knownApps = knownApps
        self.factory = factory
        self.now = now
        self.clock = clock
    }

    /// The profile type a platform's archive signs with.
    static func profileType(_ platform: Platform) -> ASCDevelopmentProfileType {
        switch platform {
        case .macOS: .macOS
        case .tvOS: .tvOS
        case .iOS, .visionOS, .watchOS: .iOS
        }
    }

    /// Whether `identifier` is the app's: its own bundle ID, one under it (`root.widget`) or a sibling that continues
    /// it with a dash (`root-Dock`, as an embedded helper app's often is). A longer name that merely starts with it
    /// (`rootX`, `root2`) is another app's. Case does not count, as it does not for Apple's bundle IDs.
    static func isOwn(_ identifier: String, root: String) -> Bool {
        let identifier = identifier.lowercased(), root = root.lowercased()
        return identifier == root || identifier.hasPrefix(root + ".") || identifier.hasPrefix(root + "-")
    }

    /// The owner of `identifier`: the one whose root is its longest match by `isOwn`; nil when none matches.
    static func owner(of identifier: String, among owners: [BundleIDOwner]) -> BundleIDOwner? {
        owners.filter { isOwn(identifier, root: $0.root) }.max { $0.root.count < $1.root.count }
    }

    /// Every team app's bundle ID as a root, named by Hangar's app for it when there is one.
    private func owners(_ apps: [ASCApp], app: App) -> [BundleIDOwner] {
        var names: [String: String] = [:]
        do {
            for known in try knownApps() { names[known.appStoreConnectAppID] = known.name }
        } catch {
            logger.error("could not read Hangar's apps to name bundle ID owners: \(error)")
        }
        return apps.filter { !$0.bundleID.isEmpty }.map {
            BundleIDOwner(root: $0.bundleID, name: names[$0.id] ?? $0.name, isThisApp: $0.id == app.appStoreConnectAppID)
        }
    }

    /// What the guest of `app`'s archive for `platform` signs with, for `bundleIDs` (nil or empty: guessed by name).
    /// Never throws: what fails becomes `missing`.
    public func provision(
        app: App, platform: Platform, useServerIdentity: Bool, bundleIDs: [String]? = nil
    ) async -> JobProvisioning {
        let listed = bundleIDs.map(Self.distinct).flatMap { $0.isEmpty ? nil : $0 }
        let key = "\(app.id.uuidString)/\(Self.profileType(platform).rawValue)/\(useServerIdentity)/"
            + (listed?.joined(separator: ",") ?? "guess")
        if let running = inFlight[key] { return await running.value }
        let task = Task {
            await self.lookUp(app: app, platform: platform, useServerIdentity: useServerIdentity, listed: listed)
        }
        inFlight[key] = task
        let result = await task.value
        inFlight[key] = nil
        return result
    }

    /// `identifiers` sorted, with IDs that differ only in case kept once, in the spelling that sorts first.
    static func distinct(_ identifiers: [String]) -> [String] {
        var seen: Set<String> = []
        return identifiers.sorted().filter { seen.insert($0.lowercased()).inserted }
    }

    /// How long to wait before each new try when App Store Connect did not answer, or refused the key. Each request may itself take
    /// URLSession's 60 s, and the worker gives up on the whole answer after 300 s.
    static let retryDelays: [Duration] = [.seconds(5), .seconds(15)]

    /// Whether App Store Connect did not answer `error`'s request (no connection, a timeout, a 5xx), so that asking
    /// again may work; a refusal (another 4xx than `isRefusedKey`'s) or an answer Hangar cannot read will not.
    static func isUnanswered(_ error: any Error) -> Bool {
        if case ASCError.http(let status, _) = error { return status >= 500 }
        return (error as NSError).domain == NSURLErrorDomain
    }

    /// Whether App Store Connect refused the key itself (HTTP 401). It sometimes does so once to a key that works
    /// before and after, so this is asked again too; each try has a new client, and so a newly signed token.
    static func isRefusedKey(_ error: any Error) -> Bool {
        if case ASCError.http(status: 401, _) = error { return true }
        return false
    }

    private func lookUp(app: App, platform: Platform, useServerIdentity: Bool, listed: [String]?) async -> JobProvisioning {
        var result: JobProvisioning
        var keyMayCome: Bool
        var delays = Self.retryDelays[...]
        while true {
            do {
                (result, keyMayCome) = try await profiles(
                    app: app, platform: platform, useServerIdentity: useServerIdentity, listed: listed)
            } catch {
                let refused = Self.isRefusedKey(error)
                let reason = refused ? Self.reason(error) : "App Store Connect could not be asked: \(Self.reason(error))"
                result = JobProvisioning(
                    missing: [MissingProfile(bundleID: app.name, reason: reason)],
                    appStoreConnectUnreachable: refused || Self.isUnanswered(error), appStoreConnectRefusedKey: refused)
                keyMayCome = true
            }
            guard result.appStoreConnectUnreachable, let delay = delays.popFirst() else { break }
            let reasons = Set(result.missing.map(\.reason)).sorted().joined(separator: "; ")
            logger.warning(
                "could not get \(app.slug)’s development profiles (\(reasons)); asking again in \(delay)",
                metadata: ["app": "\(app.slug)"])
            try? await clock.sleep(for: delay)
        }
        if keyMayCome {
            do {
                result.developmentKey = try developmentKey()
            } catch {
                logger.error("could not read the development key: \(error)")
            }
        }
        return result
    }

    static let unregisteredReason = "not registered for this team — register it in Certificates, Identifiers & Profiles"

    /// The answer, and whether the development key may come with it.
    private func profiles(
        app: App, platform: Platform, useServerIdentity: Bool, listed: [String]?
    ) async throws -> (JobProvisioning, keyMayCome: Bool) {
        func allMissing(_ reason: String) -> (JobProvisioning, keyMayCome: Bool) {
            (JobProvisioning(missing: [MissingProfile(bundleID: app.name, reason: reason)]), true)
        }
        guard useServerIdentity else {
            return allMissing("this Mac signs VM archives with its own identity, which Hangar’s profiles do not hold")
        }
        guard let credentials = try credentials() else { return allMissing("Hangar has no App Store Connect key") }
        guard credentials.issuerID?.isEmpty == false else {
            return allMissing("Hangar’s App Store Connect key is an individual key, which cannot read or create profiles")
        }
        guard let identity = try identity() else { return allMissing("Hangar has no signing certificate (Settings › Signing)") }
        let client = factory(credentials)
        let certificateID: String
        if let stored = identity.ascCertificateID {
            certificateID = stored
        } else if let found = try await client.certificateID(serialNumber: identity.serialNumber) {
            certificateID = found
        } else {
            return allMissing("App Store Connect does not list Hangar’s signing certificate (serial \(identity.serialNumber))")
        }
        // A listed request needs every team app (to tell whose an ID is); the guess needs only this one.
        let teamApps = listed == nil ? nil : try await client.apps()
        let thisApp =
            if let teamApps { teamApps.first { $0.id == app.appStoreConnectAppID } } else {
                try await client.app(id: app.appStoreConnectAppID)
            }
        guard let root = thisApp?.bundleID, !root.isEmpty else {
            return allMissing("App Store Connect has no app \(app.appStoreConnectAppID) for \(app.name)")
        }
        let type = Self.profileType(platform)
        let registered = try await client.bundleIdentifiers().filter { type.bundleIDPlatforms.contains($0.platform) }
        var result = JobProvisioning(teamID: identity.teamID)
        let bundleIDs: [ASCBundleIdentifier]
        var refused = false
        if let listed {
            let owners = owners(teamApps ?? [], app: app)
            var found: [ASCBundleIdentifier] = []
            for identifier in listed {
                if let owner = Self.owner(of: identifier, among: owners), !owner.isThisApp {
                    refused = true
                    result.missing.append(MissingProfile(bundleID: identifier, reason: "belongs to \(owner.name)"))
                    logger.warning(
                        "refused \(app.slug)’s request for a development profile for \(identifier): it belongs to \(owner.name)",
                        metadata: ["app": "\(app.slug)"])
                } else if let bundleID = registered.first(where: {
                    $0.identifier.lowercased() == identifier.lowercased()
                }) {
                    // The listed spelling stays: the guest's build settings name profiles by it, case and all.
                    found.append(
                        ASCBundleIdentifier(id: bundleID.id, identifier: identifier, platform: bundleID.platform))
                } else if platform == .macOS {
                    result.notes.append("no development profile for \(identifier): \(Self.unregisteredReason)")
                } else {
                    result.missing.append(MissingProfile(bundleID: identifier, reason: Self.unregisteredReason))
                }
            }
            bundleIDs = found
        } else {
            bundleIDs = registered.filter { Self.isOwn($0.identifier, root: root) }.sorted { $0.identifier < $1.identifier }
            guard !bundleIDs.isEmpty else {
                return (
                    JobProvisioning(missing: [MissingProfile(bundleID: root, reason: "the bundle ID is not registered for this team")]),
                    true
                )
            }
        }
        try await provide(
            bundleIDs, type: type, certificateID: certificateID, client: client, app: app, into: &result)
        let keyMayCome =
            listed == nil
            ? !result.missing.isEmpty
            : !refused && result.missing.contains { Self.isOwn($0.bundleID, root: root) }
        result.missing.sort { $0.bundleID < $1.bundleID }
        return (result, keyMayCome)
    }

    /// Reuses an active development profile with Hangar's certificate for each of `bundleIDs`, or creates one. When
    /// App Store Connect refuses the key meanwhile, it creates no more and marks `result` for another try, which finds
    /// the profiles created so far among the existing ones.
    private func provide(
        _ bundleIDs: [ASCBundleIdentifier], type: ASCDevelopmentProfileType, certificateID: String,
        client: any AppStoreConnectClient, app: App, into result: inout JobProvisioning
    ) async throws {
        guard !bundleIDs.isEmpty else { return }
        let cutoff = now().addingTimeInterval(Self.minimumValidity)
        let existing = try await client.developmentProfiles(type: type).filter {
            $0.certificateIDs.contains(certificateID) && ($0.expirationDate.map { $0 > cutoff } ?? true)
        }
        var devices: [String]?
        for bundleID in bundleIDs {
            if let profile = existing.first(where: { $0.bundleIDResourceID == bundleID.id }) {
                result.profiles.append(Self.jobProfile(profile, bundleID: bundleID.identifier))
                continue
            }
            if result.appStoreConnectRefusedKey {
                result.missing.append(MissingProfile(bundleID: bundleID.identifier, reason: Self.refusedKeyReason))
                continue
            }
            do {
                if devices == nil { devices = try await client.enabledDeviceIDs(platform: type.devicePlatform) }
                let name = Self.profileName(bundleID.identifier, on: now())
                let created = try await client.createDevelopmentProfile(
                    name: name, type: type, bundleIDResourceID: bundleID.id, certificateIDs: [certificateID],
                    deviceIDs: devices ?? [])
                let note = "created development profile “\(created.name)” (\(created.uuid)) for \(bundleID.identifier) with Hangar’s signing certificate"
                logger.notice("\(note)", metadata: ["app": "\(app.slug)"])
                result.notes.append(note)
                result.profiles.append(Self.jobProfile(created, bundleID: bundleID.identifier))
            } catch where Self.isRefusedKey(error) {
                result.appStoreConnectRefusedKey = true
                result.appStoreConnectUnreachable = true
                result.missing.append(MissingProfile(bundleID: bundleID.identifier, reason: Self.refusedKeyReason))
            } catch {
                result.missing.append(MissingProfile(
                    bundleID: bundleID.identifier, reason: "could not create its development profile: \(Self.reason(error))"))
            }
        }
    }

    /// "Hangar Development com.acme.app 2026-11-06": profile names are unique per team, hence the date.
    static func profileName(_ identifier: String, on date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd HHmm"
        return "Hangar Development \(identifier) \(formatter.string(from: date))"
    }

    static func jobProfile(_ profile: ASCProfile, bundleID: String) -> JobProvisioningProfile {
        JobProvisioningProfile(
            bundleID: bundleID, name: profile.name, uuid: profile.uuid, isMac: profile.type == .macOS, content: profile.content)
    }

    static let refusedKeyReason =
        "App Store Connect refused Hangar’s key (HTTP 401): check the key in Settings › App Store Connect"

    private static func reason(_ error: any Error) -> String {
        switch error {
        case _ where isRefusedKey(error): return refusedKeyReason
        case ASCError.http(let status, let body):
            let detail = body.split(separator: "\n").first.map { String($0.prefix(200)) } ?? ""
            return detail.isEmpty ? "HTTP \(status)" : "HTTP \(status): \(detail)"
        default: return String(describing: error)
        }
    }
}

/// A team app's bundle ID as the root of the IDs it owns, under the name the server reports it by.
struct BundleIDOwner: Equatable, Sendable {
    var root: String
    var name: String
    var isThisApp: Bool
}
