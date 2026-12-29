import Foundation
import HangarAppStoreConnect
import HangarCore
import Hummingbird

/// The first-run setup: what is configured, App Store Connect keys and the GitHub CLI login already on this Mac,
/// and installing the worker here. Key contents and tokens never leave the server; paths and key IDs do.
extension HangarServerApp {
    static let githubTokenSourceSetting = "github_token_source"

    func addSetupRoutes(to api: APIGroup) {
        api.get("setup") { _, context in
            let hostName = await localHostName.value(setup)
            let machines = try machines.all()
            let local = viewerIsLocal(context)
            return try Response.json(
                SetupStatus(
                    appStoreConnect: try ascKeys.status(.main),
                    github: try await githubStatus(), machines: machines.count, apps: try apps.all().count,
                    localWorker: hostName.map { name in machines.contains { $0.name.caseInsensitiveCompare(name) == .orderedSame } }
                        ?? false,
                    localHostName: hostName,
                    workerInstallAvailable: InstallRoutes.workerBinary(at: configuration.workerBinaryPath) != nil,
                    viewerIsLocal: local, installedWorker: local ? await setup.installedWorker() : nil,
                    tailnetName: configuration.allowedHosts.first { $0.hasSuffix(".ts.net") && !$0.hasPrefix("*") },
                    localMac: local ? setup.readLocalMac() : nil))
        }

        // MARK: App Store Connect

        api.get("setup/asc-keys") { _, context in
            try requireLocal(context)
            return try Response.json(await scanASCKeys())
        }
        api.post("setup/asc-keys/use") { request, context in
            try requireLocal(context)
            let input = try await request.decode(as: UseASCKeyRequest.self, context: context)
            // Only a file the scan finds right now: the request names a path, the server decides what it may read.
            guard let key = await scanASCKeys().first(where: { $0.path == input.path }) else {
                throw APIError(
                    code: "asc_key_not_found", message: "That key file is not one Hangar found on this Mac. Scan again or choose the file.")
            }
            guard let text = ASCKeyScanner.read(key.path) else {
                throw APIError(code: "asc_key_unreadable", message: "\(key.displayPath) cannot be read: check its permissions.")
            }
            let result = try await testAndSaveASCKey(keyID: key.keyID, issuerID: input.issuerID, privateKey: text)
            return try Response.json(result)
        }
        api.post("settings/asc-key") { request, context in
            let input = try await request.decode(as: SaveASCKeyRequest.self, context: context)
            let keyID = input.keyID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard keyID.wholeMatch(of: /[A-Za-z0-9]{1,32}/) != nil else {
                throw APIError(code: "invalid_key_id", message: "Enter the key ID: the letters and digits after AuthKey_ in the file name.")
            }
            return try Response.json(
                try await testAndSaveASCKey(keyID: keyID, issuerID: input.issuerID, privateKey: input.privateKey))
        }

        // The optional development key: a second team key, Developer role, for VM archives whose development
        // profiles the server could not provide. Never the Admin key: one that can list users is refused.
        api.post("settings/development-key") { request, context in
            let input = try await request.decode(as: SaveASCKeyRequest.self, context: context)
            return try Response.json(try await testAndSaveDevelopmentKey(input))
        }
        api.delete("settings/development-key") { _, _ in
            try ascKeys.remove(.development)
            return Response(status: .noContent)
        }

        // MARK: GitHub

        api.get("setup/github") { _, context in
            try requireLocal(context)
            return try Response.json(GitHubCLIStatus(ghLogin: await GitHubCLI(environment: setup).login()))
        }
        api.post("setup/github/use-gh") { _, context in
            try requireLocal(context)
            let token = try await GitHubCLI(environment: setup).token()
            return try Response.json(GitHubLoginResponse(login: try await saveGitHubToken(token, source: .gh)))
        }
        api.post("settings/github-token") { request, context in
            let token = try await request.decode(as: SaveGitHubTokenRequest.self, context: context).token
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty, !token.contains(where: \.isWhitespace) else {
                throw APIError(code: "invalid_token", message: "Paste the whole token: one word, no spaces.")
            }
            return try Response.json(GitHubLoginResponse(login: try await saveGitHubToken(token, source: .token)))
        }

        // MARK: This Mac

        api.get("setup/local-worker") { _, context in
            try requireLocal(context)
            guard let install = localWorkerSetup.current else {
                throw APIError(code: "not_found", message: "No worker install has run since the server started.")
            }
            return try Response.json(install)
        }
        api.post("setup/local-worker") { request, context in
            try requireLocal(context)
            // The body is optional: without one (or without a mode) the script picks its default.
            let body = try await request.body.collect(upTo: 4096)
            let input = body.readableBytes == 0
                ? LocalWorkerInstallRequest()
                : try JSONCoding.decoder.decode(LocalWorkerInstallRequest.self, from: Data(String(buffer: body).utf8))
            return try Response.json(try await startLocalWorkerInstall(buildMode: input.buildMode), status: .accepted)
        }
    }

    // MARK: This Mac only

    /// The request's socket peer is this Mac. Never a header: only the channel's remote address counts.
    func viewerIsLocal(_ context: HangarRequestContext) -> Bool {
        guard !context.relayedByProxy else { return false }
        let peer = context.remoteAddress?.ipAddress
        if let check = setup.isLocalPeer { return check(peer) }
        return LocalPeer.isLocal(peer, boundHost: configuration.host, interfaces: LocalPeer.interfaceAddresses())
    }

    /// 403 `local_only` unless the request comes from this Mac: its keys, its gh login and installing a worker
    /// here are the owner's, not any tailnet peer's.
    func requireLocal(_ context: HangarRequestContext) throws {
        guard viewerIsLocal(context) else {
            throw APIError(code: "local_only", message: "Open Hangar on this Mac to use what's installed on it.")
        }
    }

    /// The key scan, off the cooperative pool: a first look at ~/Downloads may wait on a privacy prompt.
    func scanASCKeys() async -> [FoundASCKey] {
        let scanner = ASCKeyScanner(environment: setup)
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: scanner.scan()) }
        }
    }

    // MARK: App Store Connect

    /// Asks App Store Connect for the key's apps; only a key it accepts is stored, as the server's `main` key (a
    /// setting, never a variable). A 401 without an issuer ID means a team key: 409 `issuer_required`.
    func testAndSaveASCKey(keyID: String, issuerID: String?, privateKey: String) async throws -> ASCKeyTestResult {
        let issuerID = issuerID?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        guard privateKey.contains("PRIVATE KEY") else { throw Self.invalidASCKey }
        let credentials = ASCCredentials(keyID: keyID, issuerID: issuerID, privateKeyPEM: privateKey)
        let apps: [ASCApp]
        do {
            apps = try await appStoreConnectFactory(credentials).apps()
        } catch ASCError.invalidPrivateKey {
            throw Self.invalidASCKey
        } catch ASCError.http(let status, _) where status == 401 {
            if issuerID == nil {
                throw APIError(
                    code: "issuer_required",
                    message: "This key needs its Issuer ID (App Store Connect › Users and Access › Integrations).")
            }
            throw APIError(
                code: "asc_key_rejected",
                message: "App Store Connect did not accept key \(keyID) with this Issuer ID. Check the Issuer ID, or that the key was not revoked.")
        } catch ASCError.http(let status, _) where status == 403 {
            throw APIError(
                code: "asc_key_forbidden",
                message: "App Store Connect accepted key \(keyID) but it cannot list apps. Give it the App Manager role (or Admin).")
        } catch let error as ASCError {
            throw APIError(code: "asc_unavailable", message: "App Store Connect could not be asked: \(Self.appStoreConnectReason(error)).")
        }
        try ascKeys.set(.main, AppStoreConnectKey(keyID: keyID, issuerID: issuerID, privateKey: privateKey))
        return ASCKeyTestResult(kind: issuerID == nil ? .individual : .team, keyID: keyID, appCount: apps.count)
    }

    /// Checks the development key before it is stored: a team key, not the server's own key, one that can read the
    /// team's bundle IDs (provisioning access) and cannot list users (not Admin).
    func testAndSaveDevelopmentKey(_ input: SaveASCKeyRequest) async throws -> ASCKeyTestResult {
        let keyID = input.keyID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard keyID.wholeMatch(of: /[A-Za-z0-9]{1,32}/) != nil else {
            throw APIError(code: "invalid_key_id", message: "Enter the key ID: the letters and digits after AuthKey_ in the file name.")
        }
        guard let issuerID = input.issuerID?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty else {
            throw APIError(
                code: "team_key_required",
                message: "The development key must be a team key with its Issuer ID: xcodebuild accepts only team keys.")
        }
        guard input.privateKey.contains("PRIVATE KEY") else { throw Self.invalidASCKey }
        if try ascKeys.key(.main)?.keyID == keyID {
            throw APIError(
                code: "development_key_is_main_key",
                message: "That is Hangar’s own App Store Connect key, which never enters a VM. Make a separate key with the Developer role.")
        }
        let client = appStoreConnectFactory(ASCCredentials(keyID: keyID, issuerID: issuerID, privateKeyPEM: input.privateKey))
        let count: Int
        do {
            count = try await client.bundleIdentifiers().count
            if try await client.canListUsers() {
                throw APIError(
                    code: "development_key_too_powerful",
                    message: "Key \(keyID) can manage the team’s users, so it has the Admin role. A VM’s build gets this key: make one with the Developer role and access to Certificates, Identifiers & Profiles.")
            }
        } catch ASCError.invalidPrivateKey {
            throw Self.invalidASCKey
        } catch ASCError.http(let status, _) where status == 401 {
            throw APIError(code: "asc_key_rejected", message: "App Store Connect did not accept key \(keyID) with this Issuer ID.")
        } catch ASCError.http(let status, _) where status == 403 {
            throw APIError(
                code: "asc_key_forbidden",
                message: "Key \(keyID) cannot read the team’s identifiers. Give it access to Certificates, Identifiers & Profiles.")
        } catch let error as ASCError {
            throw APIError(code: "asc_unavailable", message: "App Store Connect could not be asked: \(Self.appStoreConnectReason(error)).")
        }
        try ascKeys.set(.development, AppStoreConnectKey(keyID: keyID, issuerID: issuerID, privateKey: input.privateKey))
        return ASCKeyTestResult(kind: .team, keyID: keyID, appCount: count)
    }

    static let invalidASCKey = APIError(
        code: "invalid_asc_key", message: "That is not an App Store Connect API key (.p8). Download the key again and choose that file.")

    // MARK: GitHub

    /// Checks `token` with GitHub, then stores it as the global `HANGAR_GITHUB_TOKEN` and remembers its source.
    func saveGitHubToken(_ token: String, source: GitHubStatus.Source) async throws -> String {
        let login = try await githubAccounts.login(token: token)
        try variables.set(scope: .global, name: BuildService.tokenVariable, input: VariableInput(value: token, isSecret: true))
        try serverSettings.set(Self.githubTokenSourceSetting, source == .gh ? "gh:\(GitHubAccounts.hexHash(token))" : nil)
        return login
    }

    /// The global token's account and source; nil without a token. The login is nil when GitHub cannot be asked.
    /// The token counts as gh's only while it is the very token copied from gh.
    func githubStatus() async throws -> GitHubStatus? {
        guard let token = try globalGitHubToken() else { return nil }
        let marker = try serverSettings.value(Self.githubTokenSourceSetting)
        let source: GitHubStatus.Source = marker == "gh:\(GitHubAccounts.hexHash(token))" ? .gh : .token
        return GitHubStatus(login: await githubAccounts.cachedLogin(token: token), source: source)
    }

    // MARK: This Mac

    /// `http://<bound host>:<port>`, or the loopback address when the server listens on every interface.
    var localOrigin: String? {
        let host = ["", "0.0.0.0", "::"].contains(configuration.host) ? "127.0.0.1" : configuration.host
        return InstallScript.origin(authority: host.contains(":") ? "[\(host)]:\(configuration.port)" : "\(host):\(configuration.port)")
    }

    /// Enrolls this Mac with a fresh pairing code by running the `/install` script here, for the server's user (a
    /// launch agent, as the script installs it for anyone). `buildMode` answers the script's question (`HANGAR_VM`):
    /// `.local` enrolls the Mac with builds on, building as the server's user; `.vm` enrolls it paused and leaves
    /// `vm setup` to the owner in Terminal (it needs sudo, which the server never runs). Without one the script picks
    /// its default: VM builds on Apple silicon, local builds on Intel. The license helper needs sudo too, so a Mac that
    /// builds locally gets its command as well. Never touches a worker already set up here.
    func startLocalWorkerInstall(buildMode: WorkerBuildMode? = nil) async throws -> LocalWorkerInstall {
        if let current = localWorkerSetup.current, current.state == .running { return current }
        guard let name = await localHostName.value(setup) else {
            throw APIError(code: "host_name_unknown", message: "Hangar cannot read this Mac's name (scutil --get LocalHostName).")
        }
        if try machines.all().contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            throw APIError(code: "machine_exists", message: "\(name) is already one of Hangar's machines.")
        }
        guard InstallRoutes.workerBinary(at: configuration.workerBinaryPath) != nil else {
            throw APIError(
                code: "worker_binary_missing",
                message: "This server has no hangar-worker to install. Reinstall the server with the latest scripts/server/install-server.sh.")
        }
        guard configuration.port != 0, let origin = localOrigin else {
            throw APIError(
                code: "server_address_unusable",
                message: "The server listens on a port picked at start-up, which the worker cannot be given. Start it with --port.")
        }
        if let existing = await setup.installedWorker() {
            // The update command is only offered for the server the worker is set up for; with that unknown, any
            // command could point it at the wrong server.
            let message = if let serverURL = existing.serverURL {
                "A worker is already set up on this Mac (for \(serverURL)); to update it, run the install command again: curl -fsSL \(serverURL)/install | sh"
            } else {
                "A worker is already set up on this Mac (\(existing.agentLoaded ? "it is loaded in launchd" : "its configuration exists")), so Hangar leaves it alone. Check it with hangar-worker doctor on this Mac."
            }
            throw APIError(code: "worker_already_installed", message: message)
        }
        // The slot first, then the code: two clicks at once make one install and one code.
        guard let reserved = localWorkerSetup.reserve() else { return localWorkerSetup.current ?? LocalWorkerInstall(state: .running) }
        let code = pairings.create().code
        var environment = setup.scriptEnvironment
        environment["HANGAR_PAIRING_CODE"] = code
        environment["HANGAR_MACHINE_NAME"] = name
        // The server may itself run in a terminal, where the script would ask for a password.
        environment["HANGAR_LICENSE_HELPER"] = "0"
        switch buildMode {
        case .vm?: environment["HANGAR_VM"] = "1"
        case .local?: environment["HANGAR_VM"] = "0"
        case nil: break
        }
        if environment["HANGAR_BIN_DIR"] == nil {
            environment["HANGAR_BIN_DIR"] = URL(fileURLWithPath: setup.homeDirectory).appendingPathComponent(".local/bin").path
        }
        let worker = URL(fileURLWithPath: environment["HANGAR_BIN_DIR"]!).appendingPathComponent("hangar-worker").path
        let script = InstallScript.render(
            origin: origin, workerSHA256: WorkerBinaryDigest.current(at: configuration.workerBinaryPath))
        let installer = setup.installer
        let machines = machines
        let childEnvironment = environment
        localWorkerSetup.run(
            secret: code, vmSetupCommand: "sudo \(Self.shellWord(worker)) vm setup",
            licenseHelperCommand: "sudo \(Self.shellWord(worker)) xcode-license install",
            install: { onLine in try await installer.run(script: script, environment: childEnvironment, onLine: onLine) },
            finish: { try machines.all().first { $0.name.caseInsensitiveCompare(name) == .orderedSame } })
        return reserved
    }
}

extension HangarServerApp {
    /// `text` as one word for a shell: as it is when it needs no quoting, else in single quotes.
    static func shellWord(_ text: String) -> String {
        if !text.isEmpty, text.wholeMatch(of: /[A-Za-z0-9_\/.,:@%+=-]+/) != nil { return text }
        return "'" + text.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }
}

extension String {
    fileprivate var nilIfEmpty: String? { isEmpty ? nil : self }
}
