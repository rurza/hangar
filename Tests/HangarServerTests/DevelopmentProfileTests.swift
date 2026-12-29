import Clocks
import Foundation
import HangarAppStoreConnect
import HangarCore
import Hummingbird
import HummingbirdTesting
import Synchronization
import Testing

@testable import HangarServer

/// A fake App Store Connect for the provisioning endpoints; records every call.
final class ProvisioningASC: AppStoreConnectClient, Sendable {
    struct State {
        var bundleIDs: [ASCBundleIdentifier] = []
        var profiles: [ASCProfile] = []
        var devices: [String: [String]] = ["IOS": ["DEV1", "DEV2"], "MAC_OS": ["MAC1"]]
        var certificatesBySerial: [String: String] = [:]
        var refuseCreate: Set<String> = []
        var listsUsers = false
        var bundleIDsStatus: Int?
        /// How many of the next bundle ID requests time out, as when App Store Connect does not answer.
        var unansweredBundleIDRequests = 0
        /// How many of the next requests App Store Connect refuses with a 401: for bundle IDs, and to create a profile.
        var refusedBundleIDRequests = 0
        var refusedCreateRequests = 0
        var calls: [String] = []
        var created: [(name: String, type: ASCDevelopmentProfileType, bundle: String, certificates: [String], devices: [String])] = []
    }

    let state: Mutex<State>
    let apps: [ASCApp]

    init(_ state: State = State(), apps: [ASCApp] = [ASCApp(id: "42", name: "Legilo", bundleID: "com.acme.legilo")]) {
        self.state = Mutex(state)
        self.apps = apps
    }

    func builds(appID: String, version: String?) async throws -> [ASCBuild] { [] }
    func xcodeCloudRunNumbers(appID: String) async throws -> [Int] { [] }
    func apps() async throws -> [ASCApp] { apps }
    func appIconURL(appID: String) async throws -> String? { nil }
    func betaGroups(appID: String) async throws -> [ASCBetaGroup] { [] }
    func addBuild(_ buildID: String, toBetaGroup groupID: String) async throws {}
    func setWhatToTest(buildID: String, locale: String, text: String) async throws {}
    func createBetaGroup(appID: String, name: String, internal isInternal: Bool) async throws -> ASCBetaGroup {
        ASCBetaGroup(id: "g", name: name, isInternal: isInternal)
    }
    func submitForBetaReview(buildID: String) async throws {}

    func bundleIdentifiers() async throws -> [ASCBundleIdentifier] {
        try state.withLock {
            $0.calls.append("bundleIds")
            if $0.unansweredBundleIDRequests > 0 {
                $0.unansweredBundleIDRequests -= 1
                throw URLError(.timedOut)
            }
            if $0.refusedBundleIDRequests > 0 {
                $0.refusedBundleIDRequests -= 1
                throw ASCError.http(status: 401, body: "NOT_AUTHORIZED")
            }
            if let status = $0.bundleIDsStatus { throw ASCError.http(status: status, body: "FORBIDDEN") }
            return $0.bundleIDs
        }
    }

    func developmentProfiles(type: ASCDevelopmentProfileType) async throws -> [ASCProfile] {
        state.withLock {
            $0.calls.append("profiles \(type.rawValue)")
            return $0.profiles.filter { $0.type == type }
        }
    }

    func enabledDeviceIDs(platform: String) async throws -> [String] {
        state.withLock {
            $0.calls.append("devices \(platform)")
            return $0.devices[platform] ?? []
        }
    }

    func certificateID(serialNumber: String) async throws -> String? {
        state.withLock {
            $0.calls.append("certificate \(serialNumber)")
            return $0.certificatesBySerial[serialNumber]
        }
    }

    func canListUsers() async throws -> Bool { state.withLock { $0.listsUsers } }

    func createDevelopmentProfile(
        name: String, type: ASCDevelopmentProfileType, bundleIDResourceID: String, certificateIDs: [String],
        deviceIDs: [String]
    ) async throws -> ASCProfile {
        try state.withLock {
            $0.calls.append("create \(bundleIDResourceID)")
            if $0.refuseCreate.contains(bundleIDResourceID) {
                throw ASCError.http(status: 409, body: "ENTITY_ERROR.RELATIONSHIP.INVALID: no devices")
            }
            if $0.refusedCreateRequests > 0, !$0.created.isEmpty {
                $0.refusedCreateRequests -= 1
                throw ASCError.http(status: 401, body: "NOT_AUTHORIZED")
            }
            $0.created.append((name, type, bundleIDResourceID, certificateIDs, deviceIDs))
            let profile = ASCProfile(
                id: "P-\(bundleIDResourceID)", name: name, type: type, uuid: "UUID-\(bundleIDResourceID)",
                content: Data("profile \(bundleIDResourceID)".utf8), expirationDate: nil, bundleIDResourceID: bundleIDResourceID,
                certificateIDs: certificateIDs)
            $0.profiles.append(profile)
            return profile
        }
    }
}

@Suite(.timeLimit(.minutes(1))) struct DevelopmentProfileServiceTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let app = App(
        id: UUID(), slug: "legilo", name: "Legilo", repoURL: "r", appStoreConnectAppID: "42", createdAt: now)
    static let identity = SigningIdentityInfo(
        name: "Apple Development: Created via API", teamID: "TEAM", serialNumber: "5A1B",
        expiresAt: now.addingTimeInterval(300 * 86_400), createdAt: now, origin: .created, ascCertificateID: "CERT1")
    static let team = ASCCredentials(keyID: "ADMIN1", issuerID: "issuer", privateKeyPEM: "PEM")
    static let developmentKey = AppStoreConnectKey(keyID: "DEV1", issuerID: "issuer", privateKey: "DEVPEM")

    static func bundles() -> [ASCBundleIdentifier] {
        [
            ASCBundleIdentifier(id: "B1", identifier: "com.acme.legilo", platform: "UNIVERSAL"),
            ASCBundleIdentifier(id: "B2", identifier: "com.acme.legilo.widget", platform: "IOS"),
            ASCBundleIdentifier(id: "B3", identifier: "com.acme.legilo.mac-helper", platform: "MAC_OS"),
            // Not the app's: a prefix that is not a dot boundary, and another app.
            ASCBundleIdentifier(id: "B4", identifier: "com.acme.legiloextra", platform: "IOS"),
            ASCBundleIdentifier(id: "B5", identifier: "com.acme.batfi", platform: "IOS"),
        ]
    }

    static func profile(_ bundle: String, certificates: [String] = ["CERT1"], expires: Date? = nil, type: ASCDevelopmentProfileType = .iOS) -> ASCProfile {
        ASCProfile(
            id: "E-\(bundle)", name: "iOS Team Provisioning Profile: \(bundle)", type: type, uuid: "EXISTING-\(bundle)",
            content: Data("existing \(bundle)".utf8), expirationDate: expires, bundleIDResourceID: bundle, certificateIDs: certificates)
    }

    func service(
        _ asc: ProvisioningASC, credentials: ASCCredentials? = team, developmentKey: AppStoreConnectKey? = nil,
        identity: SigningIdentityInfo? = identity, knownApps: [App] = [app]
    ) -> DevelopmentProfileService {
        DevelopmentProfileService(
            credentials: { credentials }, developmentKey: { developmentKey }, identity: { identity },
            knownApps: { knownApps }, factory: { _ in asc }, now: { Self.now }, clock: ImmediateClock())
    }

    @Test func itUsesExistingProfilesWithHangarsCertificateAndCreatesOnlyTheMissingOnes() async {
        var state = ProvisioningASC.State()
        state.bundleIDs = Self.bundles()
        state.profiles = [
            Self.profile("B1"),
            // Without Hangar's certificate, or about to expire: not usable.
            Self.profile("B2", certificates: ["OTHER"]),
            Self.profile("B2", expires: Self.now.addingTimeInterval(3_600)),
            // Another app's.
            Self.profile("B5"),
        ]
        let asc = ProvisioningASC(state)
        let result = await service(asc, developmentKey: Self.developmentKey).provision(
            app: Self.app, platform: .iOS, useServerIdentity: true)

        #expect(result.missing.isEmpty)
        #expect(result.developmentKey == nil, "the development key comes only when a profile is missing")
        #expect(result.teamID == "TEAM", "targets without a profile sign with the certificate's team")
        #expect(result.profiles.map(\.bundleID) == ["com.acme.legilo", "com.acme.legilo.widget"])
        #expect(result.profiles.map(\.uuid) == ["EXISTING-B1", "UUID-B2"])
        #expect(result.profiles.allSatisfy { !$0.isMac })
        let created = asc.state.withLock { $0.created }
        #expect(created.count == 1)
        #expect(created.first?.bundle == "B2")
        #expect(created.first?.type == .iOS)
        #expect(created.first?.certificates == ["CERT1"])
        #expect(created.first?.devices == ["DEV1", "DEV2"])
        #expect(created.first?.name == "Hangar Development com.acme.legilo.widget 2027-01-15 0800")
        #expect(result.notes == [
            "created development profile “Hangar Development com.acme.legilo.widget 2027-01-15 0800” (UUID-B2) for com.acme.legilo.widget with Hangar’s signing certificate",
        ])
        // Only development profiles of the archive's platform are read; nothing else is asked for.
        let calls = asc.state.withLock { $0.calls }
        #expect(calls == ["bundleIds", "profiles IOS_APP_DEVELOPMENT", "devices IOS", "create B2"])
    }

    @Test func aMacArchiveUsesMacProfilesAndMacDevices() async {
        var state = ProvisioningASC.State()
        state.bundleIDs = Self.bundles()
        let asc = ProvisioningASC(state)
        let result = await service(asc).provision(app: Self.app, platform: .macOS, useServerIdentity: true)
        #expect(result.profiles.map(\.bundleID) == ["com.acme.legilo", "com.acme.legilo.mac-helper"])
        #expect(result.profiles.allSatisfy { $0.isMac })
        #expect(asc.state.withLock { $0.created.map(\.type) } == [.macOS, .macOS])
        #expect(asc.state.withLock { $0.created.map(\.devices) } == [["MAC1"], ["MAC1"]])
    }

    @Test func aSiblingThatContinuesTheBundleIDWithADashIsTheApps() async {
        var state = ProvisioningASC.State()
        state.bundleIDs = [
            ASCBundleIdentifier(id: "B1", identifier: "com.acme.legilo", platform: "MAC_OS"),
            ASCBundleIdentifier(id: "B2", identifier: "com.acme.legilo-dock", platform: "MAC_OS"),
            ASCBundleIdentifier(id: "B3", identifier: "com.acme.legilo-widget.extension", platform: "MAC_OS"),
            // Not the app's: a mere textual prefix.
            ASCBundleIdentifier(id: "B4", identifier: "com.acme.legiloX", platform: "MAC_OS"),
            ASCBundleIdentifier(id: "B5", identifier: "com.acme.legilo2", platform: "MAC_OS"),
            ASCBundleIdentifier(id: "B6", identifier: "com.acme.legilo_dock", platform: "MAC_OS"),
        ]
        let asc = ProvisioningASC(state)
        let result = await service(asc).provision(app: Self.app, platform: .macOS, useServerIdentity: true)
        #expect(result.profiles.map(\.bundleID) == [
            "com.acme.legilo", "com.acme.legilo-dock", "com.acme.legilo-widget.extension",
        ])
    }

    @Test func aProfileThatCannotBeCreatedIsMissingAndBringsTheDevelopmentKey() async {
        var state = ProvisioningASC.State()
        state.bundleIDs = Self.bundles()
        state.refuseCreate = ["B2"]
        let asc = ProvisioningASC(state)
        let result = await service(asc, developmentKey: Self.developmentKey).provision(
            app: Self.app, platform: .iOS, useServerIdentity: true)
        #expect(result.profiles.map(\.bundleID) == ["com.acme.legilo"])
        #expect(result.missing.map(\.bundleID) == ["com.acme.legilo.widget"])
        #expect(result.missing.first?.reason.contains("HTTP 409") == true)
        #expect(result.developmentKey == Self.developmentKey)
    }

    @Test func whatTheServerCannotDoIsMissingWithItsReason() async {
        var state = ProvisioningASC.State()
        state.bundleIDs = Self.bundles()
        let cases: [(DevelopmentProfileService, String)] = [
            (service(ProvisioningASC(state), credentials: nil), "Hangar has no App Store Connect key"),
            (service(ProvisioningASC(state), credentials: ASCCredentials(keyID: "I", issuerID: nil, privateKeyPEM: "P")), "individual key"),
            (service(ProvisioningASC(state), identity: nil), "Settings › Signing"),
            (service(ProvisioningASC(state, apps: [])), "no app 42"),
            (service(ProvisioningASC(ProvisioningASC.State())), "not registered"),
        ]
        for (service, reason) in cases {
            let result = await service.provision(app: Self.app, platform: .iOS, useServerIdentity: true)
            #expect(result.profiles.isEmpty)
            #expect(result.missing.first?.reason.contains(reason) == true, "\(result.missing)")
            #expect(result.developmentKey == nil)
        }
    }

    @Test func anImportedIdentityIsFoundBySerialNumber() async {
        var state = ProvisioningASC.State()
        state.bundleIDs = [ASCBundleIdentifier(id: "B1", identifier: "com.acme.legilo", platform: "IOS")]
        state.certificatesBySerial = ["5A1B": "CERT9"]
        let asc = ProvisioningASC(state)
        var identity = Self.identity
        identity.ascCertificateID = nil
        identity.origin = .imported
        let result = await service(asc, identity: identity).provision(app: Self.app, platform: .iOS, useServerIdentity: true)
        #expect(result.missing.isEmpty)
        #expect(asc.state.withLock { $0.created.first?.certificates } == ["CERT9"])
    }

    @Test func aWorkersOwnIdentityGetsNoProfilesOnlyTheDevelopmentKey() async {
        var state = ProvisioningASC.State()
        state.bundleIDs = Self.bundles()
        let asc = ProvisioningASC(state)
        let result = await service(asc, developmentKey: Self.developmentKey).provision(
            app: Self.app, platform: .iOS, useServerIdentity: false)
        #expect(result.profiles.isEmpty)
        #expect(result.developmentKey == Self.developmentKey)
        #expect(asc.state.withLock { $0.calls }.isEmpty)
    }

    static let unregistered = "not registered for this team — register it in Certificates, Identifiers & Profiles"

    @Test func aListedRequestGetsProfilesOnlyForTheListedRegisteredIDs() async {
        var state = ProvisioningASC.State()
        state.bundleIDs = Self.bundles()
        let asc = ProvisioningASC(state)
        let result = await service(asc).provision(
            app: Self.app, platform: .iOS, useServerIdentity: true,
            bundleIDs: ["com.acme.legilo.widget", "com.acme.legilo", "com.acme.legilo"])
        #expect(result.profiles.map(\.bundleID) == ["com.acme.legilo", "com.acme.legilo.widget"])
        #expect(result.missing.isEmpty)
    }

    @Test func anUnregisteredListedIDIsMissingAndBringsTheDevelopmentKey() async {
        var state = ProvisioningASC.State()
        state.bundleIDs = Self.bundles()
        let asc = ProvisioningASC(state)
        let result = await service(asc, developmentKey: Self.developmentKey).provision(
            app: Self.app, platform: .iOS, useServerIdentity: true,
            bundleIDs: ["com.acme.legilo", "com.acme.legilo.intents"])
        #expect(result.profiles.map(\.bundleID) == ["com.acme.legilo"])
        #expect(result.missing == [MissingProfile(bundleID: "com.acme.legilo.intents", reason: Self.unregistered)])
        #expect(result.developmentKey == Self.developmentKey)
    }

    @Test func onMacOSAnUnregisteredListedIDIsOnlyANote() async {
        var state = ProvisioningASC.State()
        state.bundleIDs = Self.bundles()
        let asc = ProvisioningASC(state)
        let result = await service(asc, developmentKey: Self.developmentKey).provision(
            app: Self.app, platform: .macOS, useServerIdentity: true,
            bundleIDs: ["com.acme.legilo", "com.acme.legilo-dock"])
        #expect(result.profiles.map(\.bundleID) == ["com.acme.legilo"])
        #expect(result.missing.isEmpty)
        #expect(result.developmentKey == nil)
        #expect(result.notes.contains("no development profile for com.acme.legilo-dock: \(Self.unregistered)"))
    }

    @Test func aMissingIDOutsideTheAppDoesNotBringTheKey() async {
        var state = ProvisioningASC.State()
        state.bundleIDs = Self.bundles()
        let asc = ProvisioningASC(state)
        let result = await service(asc, developmentKey: Self.developmentKey).provision(
            app: Self.app, platform: .iOS, useServerIdentity: true, bundleIDs: ["com.acme.legilo", "org.other.thing"])
        #expect(result.profiles.map(\.bundleID) == ["com.acme.legilo"])
        #expect(result.missing.map(\.bundleID) == ["org.other.thing"])
        #expect(result.developmentKey == nil)
    }

    @Test func aWholeRequestFailureOfAListedRequestStillBringsTheKey() async {
        let result = await service(ProvisioningASC(), credentials: nil, developmentKey: Self.developmentKey).provision(
            app: Self.app, platform: .iOS, useServerIdentity: true, bundleIDs: ["org.other.thing"])
        #expect(result.missing.first?.reason == "Hangar has no App Store Connect key")
        #expect(result.developmentKey == Self.developmentKey)
    }

    @Test func requestsWithDifferentListsDoNotShareAnAnswer() async {
        var state = ProvisioningASC.State()
        state.bundleIDs = Self.bundles()
        let service = service(ProvisioningASC(state))
        async let one = service.provision(
            app: Self.app, platform: .iOS, useServerIdentity: true, bundleIDs: ["com.acme.legilo"])
        async let two = service.provision(
            app: Self.app, platform: .iOS, useServerIdentity: true,
            bundleIDs: ["com.acme.legilo", "com.acme.legilo.widget"])
        let (first, second) = await (one, two)
        #expect(first.profiles.map(\.bundleID) == ["com.acme.legilo"])
        #expect(second.profiles.map(\.bundleID) == ["com.acme.legilo", "com.acme.legilo.widget"])
    }

    @Test func theLongestMatchingRootOwnsAnID() {
        let owners = [
            BundleIDOwner(root: "com.acme", name: "Acme", isThisApp: true),
            BundleIDOwner(root: "com.acme.pro", name: "Acme Pro", isThisApp: false),
        ]
        #expect(DevelopmentProfileService.owner(of: "com.acme.pro.widget", among: owners)?.name == "Acme Pro")
        #expect(DevelopmentProfileService.owner(of: "com.acme.widget", among: owners)?.name == "Acme")
        #expect(DevelopmentProfileService.owner(of: "com.acme-dock", among: owners)?.name == "Acme")
        #expect(DevelopmentProfileService.owner(of: "org.other", among: owners) == nil)
    }

    static let legiloAndBatFi = [
        ASCApp(id: "42", name: "Legilo", bundleID: "com.acme.legilo"), ASCApp(id: "7", name: "BatFi", bundleID: "com.acme.batfi"),
    ]

    @Test func anotherAppsIDIsRefusedAndKeepsTheKeyAway() async {
        var state = ProvisioningASC.State()
        state.bundleIDs = Self.bundles()
        let asc = ProvisioningASC(state, apps: Self.legiloAndBatFi)
        let result = await service(asc, developmentKey: Self.developmentKey).provision(
            app: Self.app, platform: .iOS, useServerIdentity: true,
            bundleIDs: ["com.acme.legilo", "com.acme.batfi", "com.acme.legilo.intents"])
        #expect(result.profiles.map(\.bundleID) == ["com.acme.legilo"])
        #expect(result.missing.contains(MissingProfile(bundleID: "com.acme.batfi", reason: "belongs to BatFi")))
        #expect(result.missing.contains(MissingProfile(bundleID: "com.acme.legilo.intents", reason: Self.unregistered)))
        // An own ID is missing, yet the refusal withholds the key.
        #expect(result.developmentKey == nil)
        #expect(!asc.state.withLock { $0.calls }.contains("create B5"))
    }

    @Test func aNestedAppTakesItsOwnIDsAndItsParentCannot() async {
        var state = ProvisioningASC.State()
        state.bundleIDs = [
            ASCBundleIdentifier(id: "A1", identifier: "com.acme", platform: "IOS"),
            ASCBundleIdentifier(id: "A2", identifier: "com.acme.widget", platform: "IOS"),
            ASCBundleIdentifier(id: "P1", identifier: "com.acme.pro", platform: "IOS"),
            ASCBundleIdentifier(id: "P2", identifier: "com.acme.pro.widget", platform: "IOS"),
        ]
        let apps = [
            ASCApp(id: "1", name: "Acme", bundleID: "com.acme"), ASCApp(id: "2", name: "Acme Pro", bundleID: "com.acme.pro"),
        ]
        let acme = App(id: UUID(), slug: "acme", name: "Acme", repoURL: "r", appStoreConnectAppID: "1", createdAt: Self.now)
        let pro = App(id: UUID(), slug: "acme-pro", name: "Acme Pro", repoURL: "r", appStoreConnectAppID: "2", createdAt: Self.now)

        let parent = await service(ProvisioningASC(state, apps: apps), knownApps: [acme, pro]).provision(
            app: acme, platform: .iOS, useServerIdentity: true, bundleIDs: ["com.acme", "com.acme.pro.widget"])
        #expect(parent.profiles.map(\.bundleID) == ["com.acme"])
        #expect(parent.missing == [MissingProfile(bundleID: "com.acme.pro.widget", reason: "belongs to Acme Pro")])

        let nested = await service(ProvisioningASC(state, apps: apps), knownApps: [acme, pro]).provision(
            app: pro, platform: .iOS, useServerIdentity: true, bundleIDs: ["com.acme.pro", "com.acme.pro.widget"])
        #expect(nested.profiles.map(\.bundleID) == ["com.acme.pro", "com.acme.pro.widget"])
        #expect(nested.missing.isEmpty)
    }

    @Test func aHangarAppsNameNamesTheOwner() async {
        var state = ProvisioningASC.State()
        state.bundleIDs = Self.bundles()
        let apps = [
            ASCApp(id: "42", name: "Legilo", bundleID: "com.acme.legilo"),
            ASCApp(id: "7", name: "BatFi (old)", bundleID: "com.acme.batfi"),
        ]
        let batfi = App(id: UUID(), slug: "batfi", name: "BatFi", repoURL: "r", appStoreConnectAppID: "7", createdAt: Self.now)
        let result = await service(ProvisioningASC(state, apps: apps), knownApps: [Self.app, batfi]).provision(
            app: Self.app, platform: .iOS, useServerIdentity: true, bundleIDs: ["com.acme.legilo", "com.acme.batfi"])
        #expect(result.missing == [MissingProfile(bundleID: "com.acme.batfi", reason: "belongs to BatFi")])
    }

    @Test func unreadableHangarAppsLeaveTheAppStoreConnectNames() async {
        var state = ProvisioningASC.State()
        state.bundleIDs = Self.bundles()
        struct Unreadable: Error {}
        let asc = ProvisioningASC(state, apps: Self.legiloAndBatFi)
        let service = DevelopmentProfileService(
            credentials: { Self.team }, developmentKey: { nil }, identity: { Self.identity },
            knownApps: { throw Unreadable() }, factory: { _ in asc },
            now: { Self.now })
        let result = await service.provision(
            app: Self.app, platform: .iOS, useServerIdentity: true, bundleIDs: ["com.acme.legilo", "com.acme.batfi"])
        #expect(result.profiles.map(\.bundleID) == ["com.acme.legilo"])
        #expect(result.missing == [MissingProfile(bundleID: "com.acme.batfi", reason: "belongs to BatFi")])
    }

    @Test func anIDNoKnownRootMatchesIsAccepted() async {
        var state = ProvisioningASC.State()
        state.bundleIDs = Self.bundles() + [ASCBundleIdentifier(id: "V1", identifier: "net.vendor.helper", platform: "IOS")]
        let result = await service(ProvisioningASC(state, apps: Self.legiloAndBatFi)).provision(
            app: Self.app, platform: .iOS, useServerIdentity: true, bundleIDs: ["com.acme.legilo", "net.vendor.helper"])
        #expect(result.profiles.map(\.bundleID) == ["com.acme.legilo", "net.vendor.helper"])
        #expect(result.missing.isEmpty)
    }

    @Test func aNestedAppsIDInAnotherCaseIsStillRefused() async {
        var state = ProvisioningASC.State()
        state.bundleIDs = [
            ASCBundleIdentifier(id: "A1", identifier: "com.acme", platform: "IOS"),
            ASCBundleIdentifier(id: "P1", identifier: "com.acme.pro", platform: "IOS"),
            ASCBundleIdentifier(id: "P2", identifier: "com.acme.Pro.widget", platform: "IOS"),
        ]
        let apps = [
            ASCApp(id: "1", name: "Acme", bundleID: "com.acme"), ASCApp(id: "2", name: "Acme Pro", bundleID: "com.acme.pro"),
        ]
        let acme = App(id: UUID(), slug: "acme", name: "Acme", repoURL: "r", appStoreConnectAppID: "1", createdAt: Self.now)
        let pro = App(id: UUID(), slug: "acme-pro", name: "Acme Pro", repoURL: "r", appStoreConnectAppID: "2", createdAt: Self.now)
        let asc = ProvisioningASC(state, apps: apps)
        let result = await service(asc, developmentKey: Self.developmentKey, knownApps: [acme, pro]).provision(
            app: acme, platform: .iOS, useServerIdentity: true, bundleIDs: ["com.acme", "com.acme.Pro.widget"])
        #expect(result.profiles.map(\.bundleID) == ["com.acme"])
        #expect(result.missing == [MissingProfile(bundleID: "com.acme.Pro.widget", reason: "belongs to Acme Pro")])
        #expect(result.developmentKey == nil)
        #expect(!asc.state.withLock { $0.calls }.contains("create P2"))
    }

    @Test func aListedIDInAnotherCaseGetsTheRegisteredIDsProfileUnderTheListedSpelling() async {
        var state = ProvisioningASC.State()
        state.bundleIDs = Self.bundles()
        state.profiles = [Self.profile("B2")]
        let result = await service(ProvisioningASC(state, apps: Self.legiloAndBatFi)).provision(
            app: Self.app, platform: .iOS, useServerIdentity: true,
            bundleIDs: ["com.acme.Legilo", "com.acme.legilo.Widget"])
        #expect(result.profiles.map(\.bundleID) == ["com.acme.Legilo", "com.acme.legilo.Widget"])
        #expect(result.profiles.last?.uuid == "EXISTING-B2")
        #expect(result.missing.isEmpty)
    }

    @Test func listedIDsThatDifferOnlyInCaseAreOne() async {
        var state = ProvisioningASC.State()
        state.bundleIDs = Self.bundles()
        let asc = ProvisioningASC(state, apps: Self.legiloAndBatFi)
        let result = await service(asc).provision(
            app: Self.app, platform: .iOS, useServerIdentity: true,
            bundleIDs: ["com.acme.legilo.widget", "com.acme.legilo.Widget", "com.acme.legilo"])
        // One spelling stays (the first in sorted order), and no variant is reported missing.
        #expect(result.profiles.map(\.bundleID) == ["com.acme.legilo", "com.acme.legilo.Widget"])
        #expect(result.missing.isEmpty)
        #expect(asc.state.withLock { $0.calls }.filter { $0 == "create B2" }.count == 1)
    }

    @Test func aBundleIDIsValidOnlyAsLettersDigitsDotsAndDashes() {
        #expect(JobProvisioningRequest.isValidBundleID("com.acme.legilo-dock2"))
        #expect(!JobProvisioningRequest.isValidBundleID(""))
        #expect(!JobProvisioningRequest.isValidBundleID("$(PRODUCT_BUNDLE_IDENTIFIER)"))
        #expect(!JobProvisioningRequest.isValidBundleID("com.acme.légilo"))
        #expect(!JobProvisioningRequest.isValidBundleID("com.acme_legilo"))
        #expect(JobProvisioningRequest.isValidBundleID(String(repeating: "a", count: 255)))
        #expect(!JobProvisioningRequest.isValidBundleID(String(repeating: "a", count: 256)))
        #expect(JobProvisioningRequest.maximumBundleIDs == 64)
    }

    /// Build 400000000105 of NepTunes: one timeout from App Store Connect, and the Mac archive signed without
    /// profiles and failed in Xcode. Two unanswered requests are asked again; a third, or a refusal, is final.
    @Test(arguments: [
        (unanswered: 2, status: nil as Int?, profiles: ["com.acme.legilo", "com.acme.legilo.widget"], unreachable: false),
        (unanswered: 3, status: nil, profiles: [], unreachable: true),
        (unanswered: 0, status: 403, profiles: [], unreachable: false),
    ])
    func appStoreConnectIsAskedAgainOnlyWhenItDidNotAnswer(
        unanswered: Int, status: Int?, profiles: [String], unreachable: Bool
    ) async {
        var state = ProvisioningASC.State()
        state.bundleIDs = Self.bundles()
        state.unansweredBundleIDRequests = unanswered
        state.bundleIDsStatus = status
        let result = await service(ProvisioningASC(state)).provision(app: Self.app, platform: .iOS, useServerIdentity: true)
        #expect(result.profiles.map(\.bundleID) == profiles)
        #expect(result.appStoreConnectUnreachable == unreachable)
    }

    /// A real archive lost its profiles to one 401 for a key that worked minutes later. A 401 is asked again like an
    /// unanswered request, by a new client (a client signs one token and keeps it); a third one is final and says so.
    @Test(arguments: [(refused: 2, isFinal: false), (refused: 3, isFinal: true)])
    func aRefusedKeyIsAskedAgainWithANewToken(refused: Int, isFinal: Bool) async throws {
        var state = ProvisioningASC.State()
        state.bundleIDs = Self.bundles()
        state.refusedBundleIDRequests = refused
        let asc = ProvisioningASC(state)
        let clients = Mutex(0)
        let service = DevelopmentProfileService(
            credentials: { Self.team }, developmentKey: { nil }, identity: { Self.identity }, knownApps: { [] },
            factory: { _ in
                clients.withLock { $0 += 1 }
                return asc
            }, now: { Self.now }, clock: ImmediateClock())
        let result = await service.provision(app: Self.app, platform: .macOS, useServerIdentity: true)
        #expect(clients.withLock { $0 } == 3)
        #expect(result.profiles.isEmpty == isFinal)
        #expect(result.appStoreConnectRefusedKey == isFinal)
        #expect(result.appStoreConnectUnreachable == isFinal, "an older worker stops a Mac archive only for this one")
        #expect(result.missing.map(\.reason) == (isFinal
            ? ["App Store Connect refused Hangar’s key (HTTP 401): check the key in Settings › App Store Connect"] : []))
    }

    /// A 401 in the middle of creating profiles is no missing profile either: the request is asked again, and the
    /// profile the first try created is found, not created twice.
    @Test func aKeyRefusedWhileCreatingProfilesIsAskedAgainWithoutDuplicates() async {
        var state = ProvisioningASC.State()
        state.bundleIDs = Self.bundles()
        state.refusedCreateRequests = 1
        let asc = ProvisioningASC(state)
        let result = await service(asc).provision(app: Self.app, platform: .iOS, useServerIdentity: true)
        #expect(result.missing.isEmpty && !result.appStoreConnectRefusedKey)
        #expect(result.profiles.map(\.uuid) == ["UUID-B1", "UUID-B2"])
        #expect(asc.state.withLock { $0.created }.map(\.bundle) == ["B1", "B2"])
    }

    /// A final 401 while creating profiles does not bring the development key past a refused bundle ID.
    @Test func aRefusedKeyDoesNotBringTheDevelopmentKeyForAnotherAppsID() async {
        var state = ProvisioningASC.State()
        state.bundleIDs = Self.bundles()
        state.refusedCreateRequests = 3
        let result = await service(ProvisioningASC(state, apps: Self.legiloAndBatFi), developmentKey: Self.developmentKey).provision(
            app: Self.app, platform: .iOS, useServerIdentity: true,
            bundleIDs: ["com.acme.batfi", "com.acme.legilo", "com.acme.legilo.widget"])
        #expect(result.appStoreConnectRefusedKey)
        #expect(result.developmentKey == nil)
    }

    @Test func anOlderServersAnswerReachedAppStoreConnect() throws {
        let answer = try JSONDecoder().decode(JobProvisioning.self, from: Data(#"{"profiles":[],"missing":[],"notes":[]}"#.utf8))
        #expect(!answer.appStoreConnectUnreachable && !answer.appStoreConnectRefusedKey)
    }

    @Test func aRequestWithoutAListDecodesAsTheGuess() throws {
        let request = try JSONDecoder().decode(JobProvisioningRequest.self, from: Data(#"{"useServerIdentity":true}"#.utf8))
        #expect(request.bundleIDs == nil)
    }
}

@Suite(.timeLimit(.minutes(1))) struct ProvisioningRouteTests {
    private func vmReport() -> MachineReport {
        var report = WorkerAPITests.report()
        report.vm = VMReport(slots: 1, configuredSlots: 1, freeSlots: 1, storageFreeGB: 200, networkFilter: true)
        return report
    }

    private func archiveJob(_ setup: WorkerAPITests.Setup) throws -> Job {
        try #require(setup.build.jobs.first { $0.action.kind == .archive })
    }

    @Test func aVMMacGetsProfilesForItsArchiveAndNeverTheServersKey() async throws {
        var state = ProvisioningASC.State()
        state.bundleIDs = [ASCBundleIdentifier(id: "B1", identifier: "com.acme.legilo", platform: "UNIVERSAL")]
        let asc = ProvisioningASC(state)
        let setup = try await WorkerAPITests.Setup(workflow: "ci", appStoreConnectFactory: { _ in asc })
        let server = setup.fixture.server
        try setup.fixture.storeASCKey(keyID: "ADMIN1", issuerID: "issuer", privateKey: "ADMIN-PEM")
        try server.signing.repository.save(
            JobSigningIdentity(p12: Data("p12".utf8), password: "pw"), info: DevelopmentProfileServiceTests.identity)
        try server.machines.updateReport(id: setup.machine.id, report: vmReport(), seenAt: WorkerAPITests.t0)
        let archive = try archiveJob(setup)
        let test = try #require(setup.build.jobs.first { $0.action.kind == .test })
        try await setup.fixture.test { client in
            try await client.execute(
                uri: "/api/v1/worker/jobs/\(archive.id.uuidString)/provisioning", method: .post, headers: setup.auth,
                body: try body(JobProvisioningRequest())
            ) { response throws in
                #expect(response.status == .ok)
                let result = try decode(JobProvisioning.self, response)
                #expect(result.profiles.map(\.bundleID) == ["com.acme.legilo"], "\(result.missing)")
                #expect(!String(buffer: response.body).contains("ADMIN-PEM"))
            }
            try await client.execute(
                uri: "/api/v1/worker/jobs/\(test.id.uuidString)/provisioning", method: .post, headers: setup.auth,
                body: try body(JobProvisioningRequest())
            ) { response throws in
                #expect(try decode(APIError.self, response).code == "not_a_vm_archive")
            }
        }
    }

    /// A VM archive's setup with `bundleIDs` registered for the team, the server's key and identity stored.
    private func provisioningSetup(_ bundleIDs: [String]) async throws -> (WorkerAPITests.Setup, Job) {
        var state = ProvisioningASC.State()
        state.bundleIDs = bundleIDs.enumerated().map { index, identifier in
            ASCBundleIdentifier(id: "B\(index + 1)", identifier: identifier, platform: "UNIVERSAL")
        }
        let asc = ProvisioningASC(state)
        let setup = try await WorkerAPITests.Setup(workflow: "ci", appStoreConnectFactory: { _ in asc })
        let server = setup.fixture.server
        try setup.fixture.storeASCKey(keyID: "ADMIN1", issuerID: "issuer", privateKey: "ADMIN-PEM")
        try server.signing.repository.save(
            JobSigningIdentity(p12: Data("p12".utf8), password: "pw"), info: DevelopmentProfileServiceTests.identity)
        try server.machines.updateReport(id: setup.machine.id, report: vmReport(), seenAt: WorkerAPITests.t0)
        return (setup, try archiveJob(setup))
    }

    @Test func aListedRequestIsAnsweredForItsList() async throws {
        let (setup, archive) = try await provisioningSetup(["com.acme.legilo", "com.acme.legilo-dock"])
        try await setup.fixture.test { client in
            try await client.execute(
                uri: "/api/v1/worker/jobs/\(archive.id.uuidString)/provisioning", method: .post, headers: setup.auth,
                body: try body(JobProvisioningRequest(bundleIDs: ["com.acme.legilo-dock"]))
            ) { response throws in
                #expect(response.status == .ok)
                let result = try decode(JobProvisioning.self, response)
                #expect(result.profiles.map(\.bundleID) == ["com.acme.legilo-dock"], "\(result.missing)")
            }
        }
    }

    @Test func anOversizedOrInvalidListIsRefused() async throws {
        let (setup, archive) = try await provisioningSetup(["com.acme.legilo"])
        let oversized = (0...JobProvisioningRequest.maximumBundleIDs).map { "com.acme.legilo.e\($0)" }
        #expect(oversized.count == 65)
        try await setup.fixture.test { client in
            for list in [oversized, ["com.acme.$(X)"]] {
                try await client.execute(
                    uri: "/api/v1/worker/jobs/\(archive.id.uuidString)/provisioning", method: .post, headers: setup.auth,
                    body: try body(JobProvisioningRequest(bundleIDs: list))
                ) { response throws in
                    #expect(response.status == .badRequest)
                    #expect(try decode(APIError.self, response).code == "invalid_bundle_ids")
                }
            }
        }
    }

    @Test func anOlderWorkersRequestWithoutAListGetsTheGuess() async throws {
        let (setup, archive) = try await provisioningSetup(["com.acme.legilo", "com.acme.legilo-dock"])
        try await setup.fixture.test { client in
            try await client.execute(
                uri: "/api/v1/worker/jobs/\(archive.id.uuidString)/provisioning", method: .post, headers: setup.auth,
                body: ByteBuffer(string: #"{"useServerIdentity":true}"#)
            ) { response throws in
                #expect(response.status == .ok)
                let result = try decode(JobProvisioning.self, response)
                #expect(
                    result.profiles.map(\.bundleID).sorted() == ["com.acme.legilo", "com.acme.legilo-dock"],
                    "\(result.missing)")
            }
        }
    }

    @Test func aHostMacAndAJobTokenAreRefused() async throws {
        let setup = try await WorkerAPITests.Setup(workflow: "ci")
        let server = setup.fixture.server
        let archive = try archiveJob(setup)
        try server.machines.updateReport(id: setup.machine.id, report: WorkerAPITests.report(), seenAt: WorkerAPITests.t0)
        try await setup.fixture.test { client in
            try await client.execute(
                uri: "/api/v1/worker/jobs/\(archive.id.uuidString)/provisioning", method: .post, headers: setup.auth,
                body: try body(JobProvisioningRequest())
            ) { response throws in
                #expect(try decode(APIError.self, response).code == "not_a_vm_archive")
            }
        }
        try server.machines.updateReport(id: setup.machine.id, report: vmReport(), seenAt: WorkerAPITests.t0)
        let token = try server.jobTokens.issue(jobID: archive.id, machineID: setup.machine.id, now: WorkerAPITests.t0)
        try await setup.fixture.test { client in
            try await client.execute(
                uri: "/api/v1/worker/jobs/\(archive.id.uuidString)/provisioning", method: .post,
                headers: WorkerAPITests.auth(token), body: try body(JobProvisioningRequest())
            ) { response throws in
                #expect(response.status == .forbidden)
            }
        }
    }
}

@Suite(.timeLimit(.minutes(1))) struct DevelopmentKeySettingsTests {
    static let pem = "-----BEGIN PRIVATE KEY-----\nDEV\n-----END PRIVATE KEY-----\n"

    @Test func aDeveloperTeamKeyIsStoredAndShown() async throws {
        let asc = ProvisioningASC()
        let fixture = try APIFixture(appStoreConnectFactory: { _ in asc })
        try await fixture.test { client in
            try await client.execute(
                uri: "/api/v1/settings/development-key", method: .post, headers: jsonHeaders,
                body: try body(SaveASCKeyRequest(keyID: "DEV123", issuerID: "issuer", privateKey: Self.pem))
            ) { response throws in
                #expect(response.status == .ok)
            }
            try await client.execute(uri: "/api/v1/settings", method: .get) { response throws in
                #expect(try decode(SettingsStatus.self, response).developmentKey == ASCKeyStatus(keyID: "DEV123", issuerID: "issuer"))
                #expect(!String(buffer: response.body).contains("PRIVATE"))
            }
            try await client.execute(uri: "/api/v1/settings/development-key", method: .delete) { response throws in
                #expect(response.status == .noContent)
            }
        }
        #expect(try fixture.server.ascKeys.key(.development) == nil)
        #expect(APITokenPolicy.required(method: .post, path: "settings/development-key") == nil)
    }

    @Test func anAdminKeyAnIndividualKeyAndTheServersOwnKeyAreRefused() async throws {
        var state = ProvisioningASC.State()
        state.listsUsers = true
        let asc = ProvisioningASC(state)
        let fixture = try APIFixture(appStoreConnectFactory: { _ in asc })
        try fixture.storeASCKey(keyID: "ADMIN1", issuerID: "issuer", privateKey: Self.pem)
        let cases: [(SaveASCKeyRequest, String)] = [
            (SaveASCKeyRequest(keyID: "DEV123", issuerID: "issuer", privateKey: Self.pem), "development_key_too_powerful"),
            (SaveASCKeyRequest(keyID: "DEV123", issuerID: nil, privateKey: Self.pem), "team_key_required"),
            (SaveASCKeyRequest(keyID: "ADMIN1", issuerID: "issuer", privateKey: Self.pem), "development_key_is_main_key"),
        ]
        try await fixture.test { client in
            for (request, code) in cases {
                try await client.execute(
                    uri: "/api/v1/settings/development-key", method: .post, headers: jsonHeaders, body: try body(request)
                ) { response throws in
                    #expect(try decode(APIError.self, response).code == code)
                }
            }
        }
        #expect(try fixture.server.ascKeys.key(.development) == nil)
    }

    @Test func aKeyWithoutProvisioningAccessIsRefused() async throws {
        var state = ProvisioningASC.State()
        state.bundleIDsStatus = 403
        let asc = ProvisioningASC(state)
        let fixture = try APIFixture(appStoreConnectFactory: { _ in asc })
        try await fixture.test { client in
            try await client.execute(
                uri: "/api/v1/settings/development-key", method: .post, headers: jsonHeaders,
                body: try body(SaveASCKeyRequest(keyID: "DEV123", issuerID: "issuer", privateKey: Self.pem))
            ) { response throws in
                #expect(try decode(APIError.self, response).code == "asc_key_forbidden")
            }
        }
    }
}
