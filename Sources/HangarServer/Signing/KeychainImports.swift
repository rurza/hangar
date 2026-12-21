import Foundation
import HangarCore
import Synchronization

/// Imports from a machine's keychain, in memory: the owner asks (`POST /signing/keychain/import` with a machine),
/// the machine's next heartbeat hands the request to its worker, and the worker sends the export back
/// (`POST /worker/keychain-exports/{id}`). One at a time per machine; a request no worker finished within
/// `timeout` fails. Nothing here survives a restart, and no `.p12` is kept: it goes straight to the signing service.
final class KeychainImports: Sendable {
    private struct Entry {
        var record: KeychainImport
        var createdAt: Date
    }

    private let entries = Mutex<[UUID: Entry]>([:])
    let timeout: TimeInterval

    init(timeout: TimeInterval = 300) { self.timeout = timeout }

    /// A new request for `machine`, unless one is still open there: then that one, or 409 when it is for the other
    /// certificate, since a worker exports one at a time and following it would report the wrong one.
    func create(
        machine: Machine, sha1: String, kind: SigningIdentityKind = .development, now: Date
    ) throws -> KeychainImport {
        try entries.withLock { entries in
            expire(&entries, now: now)
            if let open = entries.values.first(where: { $0.record.machineID == machine.id && Self.isOpen($0.record) }) {
                guard open.record.kind == kind else {
                    throw APIError(
                        code: "signing_busy",
                        message: "\(machine.name) is still exporting another certificate. Answer macOS’s question there, then try again.")
                }
                return open.record
            }
            let record = KeychainImport(
                id: UUID(), machineID: machine.id, machineName: machine.name, sha1: sha1, state: .waiting, kind: kind)
            entries[record.id] = Entry(record: record, createdAt: now)
            // Keep the last few finished ones for the page to read; drop the rest.
            let finished = entries.values.filter { !Self.isOpen($0.record) }.sorted { $0.createdAt > $1.createdAt }
            for old in finished.dropFirst(20) { entries[old.record.id] = nil }
            return record
        }
    }

    func find(_ id: UUID, now: Date) -> KeychainImport? {
        entries.withLock { entries in
            expire(&entries, now: now)
            return entries[id]?.record
        }
    }

    /// The request waiting for `machineID`'s worker, now handed to it (`exporting`).
    func handOut(to machineID: UUID, now: Date) -> KeychainExportRequest? {
        entries.withLock { entries in
            expire(&entries, now: now)
            guard let id = entries.first(where: { $0.value.record.machineID == machineID && $0.value.record.state == .waiting })?.key
            else { return nil }
            entries[id]?.record.state = .exporting
            return KeychainExportRequest(id: id, sha1: entries[id]!.record.sha1)
        }
    }

    /// The request `id` as `machineID`'s worker may answer it: handed to that machine and not finished. Nil otherwise.
    func claimable(_ id: UUID, by machineID: UUID, now: Date) -> KeychainImport? {
        entries.withLock { entries in
            expire(&entries, now: now)
            guard let record = entries[id]?.record, record.machineID == machineID, record.state == .exporting else { return nil }
            return record
        }
    }

    func finish(_ id: UUID, state: KeychainImport.State, message: String? = nil, status: SigningStatus? = nil) {
        entries.withLock { entries in
            entries[id]?.record.state = state
            entries[id]?.record.message = message
            entries[id]?.record.status = status
        }
    }

    private static func isOpen(_ record: KeychainImport) -> Bool { record.state == .waiting || record.state == .exporting }

    private func expire(_ entries: inout [UUID: Entry], now: Date) {
        for (id, entry) in entries where Self.isOpen(entry.record) && now.timeIntervalSince(entry.createdAt) > timeout {
            entries[id]?.record.state = .failed
            entries[id]?.record.message = entry.record.state == .waiting
                ? "\(entry.record.machineName) did not pick up the request. Check that its worker is online."
                : "Nobody allowed the export on \(entry.record.machineName) in time. Try again and click Allow there."
        }
    }
}
