import Foundation
import CommonCrypto
import CryptoKit
import SwiftProtobuf

/// Authenticated AES-256-CBC (PKCS#7) + HMAC-SHA256 channel over UKEY2-derived directional keys.
final class SecureMessageChannel {
    private let encryptKey: [UInt8]
    private let sendHmacKey: SymmetricKey
    private let decryptKey: [UInt8]
    private let recvHmacKey: SymmetricKey

    private(set) var outboundSequenceNumber: Int32 = 0
    private(set) var inboundSequenceNumber: Int32 = 0

    private static let ivSize = 16
    private static let blockSize = kCCBlockSizeAES128

    init(
        encryptKey: Data,
        sendHmacKey: SymmetricKey,
        decryptKey: Data,
        recvHmacKey: SymmetricKey
    ) throws {
        guard encryptKey.count == kCCKeySizeAES256, decryptKey.count == kCCKeySizeAES256 else {
            throw QuickShareCoreError.cryptographicError("AES-256 keys must be 32 bytes")
        }
        self.encryptKey = [UInt8](encryptKey)
        self.sendHmacKey = sendHmacKey
        self.decryptKey = [UInt8](decryptKey)
        self.recvHmacKey = recvHmacKey
    }

    func encrypt(_ offlineFrameData: Data) throws -> Data {
        guard outboundSequenceNumber < Int32.max else {
            throw QuickShareCoreError.cryptographicError("Outbound SecureMessage sequence counter exhausted")
        }
        let nextSequence = outboundSequenceNumber + 1

        var d2d = Securegcm_DeviceToDeviceMessage()
        d2d.sequenceNumber = nextSequence
        d2d.message = offlineFrameData
        let plaintext = try d2d.serializedData()

        let iv = try Data.secureRandomBytes(count: Self.ivSize)
        var ciphertext = Data(count: plaintext.count + Self.blockSize)
        var encryptedLength = 0

        let status: CCCryptorStatus = ciphertext.withUnsafeMutableBytes { outBuf in
            plaintext.withUnsafeBytes { inBuf in
                iv.withUnsafeBytes { ivBuf in
                    encryptKey.withUnsafeBytes { keyBuf in
                        CCCrypt(
                            CCOperation(kCCEncrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyBuf.baseAddress,
                            kCCKeySizeAES256,
                            ivBuf.baseAddress,
                            inBuf.baseAddress,
                            plaintext.count,
                            outBuf.baseAddress,
                            outBuf.count,
                            &encryptedLength
                        )
                    }
                }
            }
        }

        guard status == kCCSuccess, encryptedLength <= ciphertext.count else {
            throw QuickShareCoreError.cryptographicError("AES-256-CBC encryption failed with status \(status)")
        }

        var metadata = Securegcm_GcmMetadata()
        metadata.type = .deviceToDeviceMessage
        metadata.version = 1

        var header = Securemessage_Header()
        header.encryptionScheme = .aes256Cbc
        header.signatureScheme = .hmacSha256
        header.iv = iv
        header.publicMetadata = try metadata.serializedData()

        var headerAndBody = Securemessage_HeaderAndBody()
        headerAndBody.header = header
        headerAndBody.body = ciphertext.prefix(encryptedLength)

        let serializedHeaderAndBody = try headerAndBody.serializedData()
        let mac = HMAC<SHA256>.authenticationCode(for: serializedHeaderAndBody, using: sendHmacKey)

        var secureMessage = Securemessage_SecureMessage()
        secureMessage.headerAndBody = serializedHeaderAndBody
        secureMessage.signature = Data(mac)

        outboundSequenceNumber = nextSequence
        return try secureMessage.serializedData()
    }

    func decrypt(_ secureMessageData: Data) throws -> Data {
        let smsg: Securemessage_SecureMessage
        do {
            smsg = try Securemessage_SecureMessage(serializedData: secureMessageData)
        } catch {
            throw QuickShareCoreError.protocolError("Invalid SecureMessage protobuf: \(error.localizedDescription)")
        }

        guard smsg.hasSignature, smsg.hasHeaderAndBody, !smsg.signature.isEmpty else {
            throw QuickShareCoreError.requiredFieldMissing("SecureMessage.signature|header_and_body")
        }

        // Verify HMAC before parsing HeaderAndBody or attempting decryption.
        guard HMAC<SHA256>.isValidAuthenticationCode(
            smsg.signature,
            authenticating: smsg.headerAndBody,
            using: recvHmacKey
        ) else {
            throw QuickShareCoreError.cryptographicError("SecureMessage HMAC verification failed")
        }

        let headerAndBody: Securemessage_HeaderAndBody
        do {
            headerAndBody = try Securemessage_HeaderAndBody(serializedData: smsg.headerAndBody)
        } catch {
            throw QuickShareCoreError.protocolError("Invalid SecureMessage HeaderAndBody: \(error.localizedDescription)")
        }

        guard headerAndBody.hasHeader, headerAndBody.hasBody else {
            throw QuickShareCoreError.requiredFieldMissing("HeaderAndBody.header|body")
        }

        let header = headerAndBody.header
        guard header.hasEncryptionScheme, header.encryptionScheme == .aes256Cbc else {
            throw QuickShareCoreError.cryptographicError("Unsupported SecureMessage encryption scheme")
        }
        guard header.hasSignatureScheme, header.signatureScheme == .hmacSha256 else {
            throw QuickShareCoreError.cryptographicError("Unsupported SecureMessage signature scheme")
        }
        guard header.hasIv, header.iv.count == Self.ivSize else {
            throw QuickShareCoreError.cryptographicError("Invalid AES-CBC IV length (\(header.iv.count))")
        }
        guard header.hasPublicMetadata else {
            throw QuickShareCoreError.requiredFieldMissing("Header.public_metadata")
        }

        let metadata: Securegcm_GcmMetadata
        do {
            metadata = try Securegcm_GcmMetadata(serializedData: header.publicMetadata)
        } catch {
            throw QuickShareCoreError.cryptographicError("Invalid SecureMessage public_metadata")
        }
        guard metadata.hasType, metadata.type == .deviceToDeviceMessage,
              metadata.hasVersion, metadata.version == 1 else {
            throw QuickShareCoreError.cryptographicError("Unexpected SecureMessage metadata type or version")
        }

        let body = headerAndBody.body
        guard !body.isEmpty, body.count % Self.blockSize == 0 else {
            throw QuickShareCoreError.cryptographicError("Invalid AES-CBC ciphertext block alignment (\(body.count) bytes)")
        }

        var plaintext = Data(count: body.count)
        var decryptedLength = 0
        let iv = header.iv

        let status: CCCryptorStatus = plaintext.withUnsafeMutableBytes { outBuf in
            body.withUnsafeBytes { inBuf in
                iv.withUnsafeBytes { ivBuf in
                    decryptKey.withUnsafeBytes { keyBuf in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyBuf.baseAddress,
                            kCCKeySizeAES256,
                            ivBuf.baseAddress,
                            inBuf.baseAddress,
                            body.count,
                            outBuf.baseAddress,
                            outBuf.count,
                            &decryptedLength
                        )
                    }
                }
            }
        }

        guard status == kCCSuccess, decryptedLength <= plaintext.count else {
            throw QuickShareCoreError.cryptographicError("AES-256-CBC decryption failed with status \(status)")
        }

        let d2dMessage: Securegcm_DeviceToDeviceMessage
        do {
            d2dMessage = try Securegcm_DeviceToDeviceMessage(serializedData: plaintext.prefix(decryptedLength))
        } catch {
            throw QuickShareCoreError.protocolError("Invalid decrypted DeviceToDeviceMessage")
        }

        guard d2dMessage.hasSequenceNumber, d2dMessage.hasMessage else {
            throw QuickShareCoreError.requiredFieldMissing("DeviceToDeviceMessage.sequence_number|message")
        }

        guard inboundSequenceNumber < Int32.max else {
            throw QuickShareCoreError.cryptographicError("Inbound SecureMessage sequence counter exhausted")
        }
        let expectedSequence = inboundSequenceNumber + 1
        guard d2dMessage.sequenceNumber == expectedSequence else {
            throw QuickShareCoreError.cryptographicError(
                "Invalid sequence number (expected \(expectedSequence), got \(d2dMessage.sequenceNumber))"
            )
        }
        inboundSequenceNumber = expectedSequence
        return d2dMessage.message
    }
}
