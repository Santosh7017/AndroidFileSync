import Foundation
import CryptoKit
@preconcurrency import SwiftECC
@preconcurrency import BigInt

/// Owns a fresh P-256 keypair, QR URL, advertising token, name decryption key, and signature helper for one pending send.
public final class QuickShareQRSession: @unchecked Sendable {
    public enum MatchResult: Sendable, Equatable {
        case noMatch
        case matchedVisible
        case matchedHidden(decryptedName: String)
        case matchedHiddenUnsupported(decryptedName: String)
    }

    public let generation: UUID
    public let urlString: String
    public let versionedPublicKeyData: Data
    public let advertisingToken: Data
    public let nameEncryptionKey: SymmetricKey

    private let domain: Domain
    private let publicKey: ECPublicKey
    private let privateKey: ECPrivateKey

    public convenience init(generation: UUID = UUID()) throws {
        let domain = Domain.instance(curve: .EC256r1)
        let (pubKey, privKey) = domain.makeKeyPair()
        try self.init(generation: generation, domain: domain, publicKey: pubKey, privateKey: privKey)
    }

    init(generation: UUID = UUID(), domain: Domain, publicKey: ECPublicKey, privateKey: ECPrivateKey) throws {
        self.generation = generation
        self.domain = domain
        self.publicKey = publicKey
        self.privateKey = privateKey

        let encoded = try Self.encodeVersionedCompressedPublicKey(publicKey, domain: domain)
        self.versionedPublicKeyData = encoded

        let ikm = SymmetricKey(data: encoded)
        self.advertisingToken = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: ikm,
            salt: Data(),
            info: Data("advertisingContext".utf8),
            outputByteCount: 16
        ).rawDataRepresentation
        self.nameEncryptionKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: ikm,
            salt: Data(),
            info: Data("encryptionKey".utf8),
            outputByteCount: 16
        )

        self.urlString = "https://quickshare.google/qrcode#key=\(encoded.quickShareURLSafeBase64EncodedString())"
    }

    /// Serializes `[0x00, 0x00]` + SEC1 compressed P-256 point (`0x02/0x03 || 32-byte big-endian unsigned X`).
    public static func encodeVersionedCompressedPublicKey(
        _ publicKey: ECPublicKey,
        domain: Domain = Domain.instance(curve: .EC256r1)
    ) throws -> Data {
        let compressedPoint = try domain.encodePoint(publicKey.w, true)
        guard compressedPoint.count == 33,
              compressedPoint[0] == 0x02 || compressedPoint[0] == 0x03 else {
            throw QuickShareCoreError.cryptographicError("Unexpected compressed P-256 point encoding length")
        }
        var keyData = Data(capacity: 35)
        keyData.append(contentsOf: [0x00, 0x00])
        keyData.append(contentsOf: compressedPoint)
        return keyData
    }

    public static func decodeVersionedCompressedPublicKey(
        _ data: Data,
        domain: Domain = Domain.instance(curve: .EC256r1)
    ) throws -> ECPublicKey {
        guard data.count == 35 else {
            throw QuickShareCoreError.cryptographicError("QR public key must be 35 bytes, got \(data.count)")
        }
        guard data[0] == 0x00, data[1] == 0x00 else {
            throw QuickShareCoreError.cryptographicError("Unsupported QR public key version")
        }
        let compressedPoint = [UInt8](data[2..<35])
        let point = try domain.decodePoint(compressedPoint)
        return try ECPublicKey(domain: domain, w: point)
    }

    /// Evaluates whether a discovered peer's TLV `type = 1` QR data matches this QR session.
    public func evaluatePeerQRData(_ qrData: Data, allowHiddenReceivers: Bool) -> MatchResult {
        if qrData == advertisingToken {
            return .matchedVisible
        }
        // Hidden format: 12-byte nonce + ciphertext (> 0 bytes) + 16-byte GCM tag
        guard qrData.count > 28 else {
            return .noMatch
        }
        do {
            let box = try AES.GCM.SealedBox(combined: qrData)
            let decrypted = try AES.GCM.open(box, using: nameEncryptionKey, authenticating: advertisingToken)
            guard let name = String(data: decrypted, encoding: .utf8), !name.isEmpty else {
                return .noMatch
            }
            return allowHiddenReceivers
                ? .matchedHidden(decryptedName: name)
                : .matchedHiddenUnsupported(decryptedName: name)
        } catch {
            return .noMatch
        }
    }

    /// Produces the 64-byte IEEE P1363 `R || S` ECDSA signature over `authKey` bytes.
    public func signAuthKey(_ authKey: SymmetricKey) throws -> Data {
        let authBytes = [UInt8](authKey.rawDataRepresentation)
        let signature = privateKey.sign(msg: authBytes, deterministic: true)
        let rBytes = Data(signature.r).leftPadded(toByteCount: 32)
        let sBytes = Data(signature.s).leftPadded(toByteCount: 32)
        guard rBytes.count == 32, sBytes.count == 32 else {
            throw QuickShareCoreError.cryptographicError("Invalid P-256 signature component length")
        }
        return rBytes + sBytes
    }

    /// Verification helper for tests and fixtures.
    public static func verifySignature(
        _ raw64Signature: Data,
        forAuthKey authKey: Data,
        versionedPublicKeyData: Data
    ) -> Bool {
        guard raw64Signature.count == 64 else { return false }
        let domain = Domain.instance(curve: .EC256r1)
        guard let pubKey = try? decodeVersionedCompressedPublicKey(versionedPublicKeyData, domain: domain) else {
            return false
        }
        let sig = ECSignature(
            domain: domain,
            r: [UInt8](raw64Signature.prefix(32)),
            s: [UInt8](raw64Signature.suffix(32))
        )
        return pubKey.verify(signature: sig, msg: [UInt8](authKey))
    }
}
