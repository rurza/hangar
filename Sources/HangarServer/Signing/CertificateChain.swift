import Foundation
import Security

/// Finds the intermediates that issued `certificate`, its own issuer first, without the root every Mac has. `others`
/// are the certificates its `.p12` held besides it. Everything is DER; empty when no issuer was found.
public typealias CertificateIssuers = @Sendable (_ certificate: Data, _ others: [Data]) async throws -> [Data]

/// The certificates between a signing certificate and Apple's root. A Mac that never signed anything may not have
/// them, and codesign fails without them, so Hangar stores them next to a certificate it hands to other Macs.
public enum CertificateChain {
    /// From what the `.p12` held, this Mac, or the address the certificate names for its issuer.
    public static let issuers: CertificateIssuers = { certificate, others in
        try await offCooperativePool {
            let certificates = ([certificate] + others).compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
            var created: SecTrust?
            guard SecTrustCreateWithCertificates(certificates as CFArray, SecPolicyCreateBasicX509(), &created) == errSecSuccess,
                let trust = created
            else { return [] }
            SecTrustSetNetworkFetchAllowed(trust, true)
            // Only builds the chain: whether this Mac trusts it says nothing about the Macs that will sign.
            _ = SecTrustEvaluateWithError(trust, nil)
            return intermediates(in: SecTrustCopyCertificateChain(trust) as? [SecCertificate] ?? [])
        }
    }

    /// `chain` starts with the signing certificate; a certificate that issued itself is a root.
    static func intermediates(in chain: [SecCertificate]) -> [Data] {
        chain.dropFirst()
            .filter { SecCertificateCopyNormalizedSubjectSequence($0) != SecCertificateCopyNormalizedIssuerSequence($0) }
            .map { SecCertificateCopyData($0) as Data }
    }
}

/// Runs `work` on a thread that may block: the Security framework waits for the keychain, for the network, or for
/// someone to answer macOS's prompt.
func offCooperativePool<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async { continuation.resume(with: Result { try work() }) }
    }
}
