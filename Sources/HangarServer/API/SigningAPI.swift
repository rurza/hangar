import Foundation
import HangarCore
import Hummingbird

/// Settings › Signing: the server's Apple Development identity (`signing`) and the owner's Developer ID one
/// (`signing/developer-id`). `GET` shows what an identity says about itself, never the `.p12` or its password.
/// Creating, importing and removing take the owner (the web UI or the CLI), or an API token of the `owner` scope:
/// `APITokenPolicy` has no narrower one for them, and MCP refuses an owner's, so no agent may.
extension HangarServerApp {
    func addSigningRoutes(to api: APIGroup) {
        api.get("signing") { _, _ in
            try Response.json(try signing.status())
        }
        // Create, or Renew within 30 days of expiry: the only route that asks App Store Connect for a certificate.
        api.post("signing/certificate") { _, _ in
            try Response.json(try await signing.create(), status: .created)
        }
        api.post("signing/import") { request, context in
            let input = try await request.decode(as: ImportSigningIdentityRequest.self, context: context)
            return try Response.json(try await signing.importIdentity(p12: input.p12, password: input.password), status: .created)
        }
        // The Developer ID identity: imported and removed, never created or revoked.
        api.get("signing/developer-id") { _, _ in
            try Response.json(try developerID.status())
        }
        api.post("signing/developer-id/import") { request, context in
            let input = try await request.decode(as: ImportSigningIdentityRequest.self, context: context)
            return try Response.json(try await developerID.importIdentity(p12: input.p12, password: input.password), status: .created)
        }
        api.delete("signing/developer-id") { _, _ in
            try Response.json(try await developerID.remove())
        }
        // The server Mac's own keychain: only from that Mac, since the export prompt appears there. Development
        // identities, or with `?kind=developer-id` the Developer ID ones.
        api.get("signing/keychain") { request, context in
            try requireLocal(context)
            let name = request.query.get("kind") ?? SigningIdentityKind.development.rawValue
            guard let kind = SigningIdentityKind(rawValue: name) else {
                throw APIError(code: "invalid_request", message: "'kind' is 'development' or 'developer-id'.")
            }
            return try Response.json(try await keychainIdentities(kind))
        }
        // From the server Mac (the page must be open there), or with `machineID` from that machine's keychain: then
        // its worker exports it after its next heartbeat and `202` answers with the import to follow.
        api.post("signing/keychain/import") { request, context in
            let input = try await request.decode(as: ImportKeychainIdentityRequest.self, context: context)
            if input.machineID == nil { try requireLocal(context) }
            let kind = input.kind ?? .development
            // Refused before macOS asks about the key, not after.
            try identityService(kind).requireNoneStored()
            if let machineID = input.machineID {
                guard let machine = try machines.find(nameOrID: machineID.uuidString) else {
                    throw APIError(code: "machine_not_found", message: "No machine \(machineID.uuidString).")
                }
                guard machine.report?.identities(kind)?.contains(where: { $0.sha1 == input.sha1.uppercased() }) == true else {
                    throw APIError(code: "not_found", message: "\(machine.name) does not report that certificate in its keychain.")
                }
                return try Response.json(
                    try keychainImports.create(machine: machine, sha1: input.sha1.uppercased(), kind: kind, now: now()),
                    status: .accepted)
            }
            let password = randomP12Password()
            let p12 = try await exportFromKeychain(sha1: input.sha1, password: password)
            return try Response.json(
                try await identityService(kind).importIdentity(p12: p12, password: password), status: .created)
        }
        api.get("signing/keychain/imports/:id") { _, context in
            guard let id = UUID(uuidString: try context.parameters.require("id")), let found = keychainImports.find(id, now: now())
            else { throw APIError(code: "not_found", message: "No such keychain import.") }
            return try Response.json(found)
        }
        // Deletes the stored copy only; the certificate is not revoked.
        api.delete("signing") { _, _ in
            try Response.json(try await signing.remove())
        }
    }
}

extension HangarServerApp {
    var keychainSource: any KeychainIdentitySource { setup.keychain ?? LoginKeychainIdentities() }

    func identityService(_ kind: SigningIdentityKind) -> SigningIdentityService {
        switch kind {
        case .development: signing
        case .developerID: developerID
        }
    }

    /// Off the cooperative pool: the Security framework may wait on the keychain.
    func keychainIdentities(_ kind: SigningIdentityKind) async throws -> [KeychainIdentity] {
        let source = keychainSource
        let date = self.now()
        return try await offCooperativePool {
            do { return try source.identities(kind, now: date) } catch let error as KeychainIdentityError {
                throw APIError(code: "keychain_unavailable", message: error.description)
            }
        }
    }

    /// Off the cooperative pool: the export waits for the owner to answer macOS's prompt about the private key.
    func exportFromKeychain(sha1: String, password: String) async throws -> Data {
        let source = keychainSource
        return try await offCooperativePool {
            do { return try source.exportP12(sha1: sha1, password: password) } catch let error as KeychainIdentityError {
                if case .notFound = error { throw APIError(code: "not_found", message: error.description) }
                throw APIError(code: "keychain_export_refused", message: error.description)
            }
        }
    }
}
