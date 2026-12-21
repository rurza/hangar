import Foundation
import Testing

/// What the two cards of Settings › Signing offer (Web/assets/signing-model.js), run in JXA.
@Suite(.timeLimit(.minutes(1))) struct SigningModelTests {
    /// Each card offers its own kind of certificate, one that several Macs have only once and from the server's Mac
    /// if it is there. A Mac without a report, or whose worker does not list a kind yet, has none to offer.
    @Test(arguments: [("development", "DEV1@server, DEV2@mini"), ("developerID", "ID1@macbook, ID2@mini")])
    func eachCardOffersItsOwnCertificatesOnce(kind: String, offered: String) throws {
        let json = #"""
            {"local": {"development": [{"sha1": "DEV1"}], "developerID": []},
             "machines": [
               {"name": "new"},
               {"name": "old", "report": {"developmentIdentities": [{"sha1": "DEV1"}]}},
               {"name": "macbook", "report": {"developmentIdentities": [], "developerIDIdentities": [{"sha1": "ID1"}]}},
               {"name": "mini", "report": {"developmentIdentities": [{"sha1": "DEV2"}, {"sha1": "DEV1"}],
                                           "developerIDIdentities": [{"sha1": "ID1"}, {"sha1": "ID2"}]}}
             ]}
            """#
        let found = try WorkflowYAMLRoundTripTests.runJXA(json: json, files: ["signing-model.js"], """
            foundCertificates(signingKinds.\(kind), input.local.\(kind), input.machines)
              .map((found) => `${found.identity.sha1}@${found.source?.name ?? 'server'}`).join(', ')
            """)
        #expect(found == offered)
    }

    /// With an individual key the Mac's Xcode account signs: a card that says every Mac gets this certificate would
    /// send the owner looking in the wrong place when an export fails.
    @Test(arguments: [(true, "A Mac without its own Developer ID certificate gets this one"), (false, "the Apple account in each Mac’s Xcode signs")])
    func theDeveloperIDCardSaysWhenItsCertificateIsNotUsed(teamKey: Bool, says: String) throws {
        let note = try WorkflowYAMLRoundTripTests.runJXA(
            json: "\(teamKey)", files: ["signing-model.js"], "signingKinds.developerID.note({ state: 'active' }, input)")
        #expect(note.contains(says), "\(note)")
    }
}
