import Foundation
import CryptoKit
@preconcurrency import SwiftECC
@preconcurrency import BigInt

enum UKEY2Role: Sendable, Equatable {
    case client
    case server
}

struct UKEY2AlertPayload: Error, Sendable {
    let alertType: Securegcm_Ukey2Alert.AlertType
    let message: String
    let serializedAlertMessage: Data?
}

struct UKEY2Result {
    let authKey: SymmetricKey
    let pinCode: String
    let nextSecret: SymmetricKey
    let encryptKey: Data
    let sendHmacKey: SymmetricKey
    let decryptKey: Data
    let recvHmacKey: SymmetricKey

    func makeSecureChannel() throws -> SecureMessageChannel {
        try SecureMessageChannel(
            encryptKey: encryptKey,
            sendHmacKey: sendHmacKey,
            decryptKey: decryptKey,
            recvHmacKey: recvHmacKey
        )
    }
}

/// Pure, testable UKEY2 handshake and key derivation engine (Version 1, P256_SHA512, AES_256_CBC-HMAC_SHA256).
final class UKEY2Engine {
    static let expectedVersion: Int32 = 1
    static let expectedNextProtocol = "AES_256_CBC-HMAC_SHA256"
    static let requiredNonceLength = 32
    static let requiredCommitmentLength = 64

    enum State: Equatable {
        case initial
        case clientSentInit
        case serverSentInit
        case completed
        case failed
    }

    let role: UKEY2Role
    private(set) var state: State = .initial

    private let domain = Domain.instance(curve: .EC256r1)
    private var localKeyPair: (publicKey: ECPublicKey, privateKey: ECPrivateKey)?
    private var clientInitBytes: Data?
    private var serverInitBytes: Data?
    private var prebuiltClientFinishBytes: Data?
    private var serverExpectedCommitment: Data?

    init(role: UKEY2Role) {
        self.role = role
    }

    // MARK: - Client Role

    func makeClientInit() throws -> Data {
        guard role == .client, state == .initial else {
            throw QuickShareCoreError.ukey2Error("Invalid UKEY2 state for ClientInit")
        }

        let pair = domain.makeKeyPair()
        localKeyPair = (pair.0, pair.1)

        var finishProto = Securegcm_Ukey2ClientFinished()
        finishProto.publicKey = try Self.encodeP256PublicKey(pair.0).serializedData()

        var finishMsg = Securegcm_Ukey2Message()
        finishMsg.messageType = .clientFinish
        finishMsg.messageData = try finishProto.serializedData()
        let finishBytes = try finishMsg.serializedData()
        prebuiltClientFinishBytes = finishBytes

        let commitmentDigest = Data(SHA512.hash(data: finishBytes))
        var commitment = Securegcm_Ukey2ClientInit.CipherCommitment()
        commitment.handshakeCipher = .p256Sha512
        commitment.commitment = commitmentDigest

        var clientInit = Securegcm_Ukey2ClientInit()
        clientInit.version = Self.expectedVersion
        clientInit.random = try Data.secureRandomBytes(count: Self.requiredNonceLength)
        clientInit.cipherCommitments = [commitment]
        clientInit.nextProtocol = Self.expectedNextProtocol

        var initMsg = Securegcm_Ukey2Message()
        initMsg.messageType = .clientInit
        initMsg.messageData = try clientInit.serializedData()
        let initBytes = try initMsg.serializedData()

        clientInitBytes = initBytes
        state = .clientSentInit
        return initBytes
    }

    func processServerInit(_ rawData: Data) throws -> (clientFinishedBytes: Data, result: UKEY2Result) {
        guard role == .client, state == .clientSentInit else {
            throw QuickShareCoreError.ukey2Error("Unexpected ServerInit state")
        }

        let outer: Securegcm_Ukey2Message
        do {
            outer = try Securegcm_Ukey2Message(serializedData: rawData)
        } catch {
            state = .failed
            throw makeAlert(.badMessage, message: "Malformed UKEY2 outer message")
        }

        guard outer.hasMessageType, outer.hasMessageData else {
            state = .failed
            throw makeAlert(.badMessageType, message: "Missing UKEY2 message_type or message_data")
        }

        if outer.messageType == .alert {
            state = .failed
            let alertText = (try? Securegcm_Ukey2Alert(serializedData: outer.messageData))
                .map { "Peer sent UKEY2 alert \($0.type): \($0.errorMessage)" } ?? "Peer sent UKEY2 alert"
            throw QuickShareCoreError.ukey2Error(alertText)
        }

        guard outer.messageType == .serverInit else {
            state = .failed
            throw makeAlert(.incorrectMessage, message: "Expected SERVER_INIT, got \(outer.messageType)")
        }

        let serverInit: Securegcm_Ukey2ServerInit
        do {
            serverInit = try Securegcm_Ukey2ServerInit(serializedData: outer.messageData)
        } catch {
            state = .failed
            throw makeAlert(.badMessageData, message: "Malformed Ukey2ServerInit")
        }

        guard serverInit.hasVersion, serverInit.version == Self.expectedVersion else {
            state = .failed
            throw makeAlert(.badVersion, message: "Unsupported UKEY2 version \(serverInit.version)")
        }
        guard serverInit.hasRandom, serverInit.random.count == Self.requiredNonceLength else {
            state = .failed
            throw makeAlert(.badRandom, message: "Server nonce must be 32 bytes")
        }
        guard serverInit.hasHandshakeCipher, serverInit.handshakeCipher == .p256Sha512 else {
            state = .failed
            throw makeAlert(.badHandshakeCipher, message: "Server selected unsupported cipher \(serverInit.handshakeCipher)")
        }
        guard serverInit.hasPublicKey else {
            state = .failed
            throw makeAlert(.badPublicKey, message: "ServerInit missing public_key")
        }

        let peerKey: ECPublicKey
        do {
            let genericKey = try Securemessage_GenericPublicKey(serializedData: serverInit.publicKey)
            peerKey = try Self.decodeP256PublicKey(genericKey, domain: domain)
        } catch {
            state = .failed
            throw makeAlert(.badPublicKey, message: "Invalid ServerInit P-256 public key: \(error.localizedDescription)")
        }

        guard let localPair = localKeyPair,
              let initBytes = clientInitBytes,
              let finishBytes = prebuiltClientFinishBytes else {
            state = .failed
            throw QuickShareCoreError.ukey2Error("Missing internal client UKEY2 handshake state")
        }

        serverInitBytes = rawData
        let transcript = initBytes + rawData
        let result = try Self.deriveSessionKeys(
            role: .client,
            localPrivateKey: localPair.privateKey,
            peerPublicKey: peerKey,
            transcript: transcript
        )

        state = .completed
        return (finishBytes, result)
    }

    // MARK: - Server Role

    func processClientInitAndMakeServerInit(_ rawData: Data) throws -> Data {
        guard role == .server, state == .initial else {
            throw QuickShareCoreError.ukey2Error("Invalid UKEY2 state for ClientInit")
        }

        let outer: Securegcm_Ukey2Message
        do {
            outer = try Securegcm_Ukey2Message(serializedData: rawData)
        } catch {
            state = .failed
            throw makeAlert(.badMessage, message: "Malformed UKEY2 outer message")
        }

        guard outer.hasMessageType, outer.hasMessageData else {
            state = .failed
            throw makeAlert(.badMessageType, message: "Missing UKEY2 message_type or message_data")
        }

        if outer.messageType == .alert {
            state = .failed
            throw QuickShareCoreError.ukey2Error("Peer sent UKEY2 alert")
        }

        guard outer.messageType == .clientInit else {
            state = .failed
            throw makeAlert(.incorrectMessage, message: "Expected CLIENT_INIT, got \(outer.messageType)")
        }

        let clientInit: Securegcm_Ukey2ClientInit
        do {
            clientInit = try Securegcm_Ukey2ClientInit(serializedData: outer.messageData)
        } catch {
            state = .failed
            throw makeAlert(.badMessageData, message: "Malformed Ukey2ClientInit")
        }

        guard clientInit.hasVersion, clientInit.version == Self.expectedVersion else {
            state = .failed
            throw makeAlert(.badVersion, message: "Unsupported UKEY2 version \(clientInit.version)")
        }
        guard clientInit.hasRandom, clientInit.random.count == Self.requiredNonceLength else {
            state = .failed
            throw makeAlert(.badRandom, message: "Client nonce must be 32 bytes")
        }
        guard clientInit.hasNextProtocol, clientInit.nextProtocol == Self.expectedNextProtocol else {
            state = .failed
            throw makeAlert(.badNextProtocol, message: "Unsupported next protocol \"\(clientInit.nextProtocol)\"")
        }

        guard let matchedCommitment = clientInit.cipherCommitments.first(where: {
            $0.hasHandshakeCipher && $0.handshakeCipher == .p256Sha512
                && $0.hasCommitment && $0.commitment.count == Self.requiredCommitmentLength
        }) else {
            state = .failed
            throw makeAlert(.badHandshakeCipher, message: "No valid P256_SHA512 commitment provided")
        }

        clientInitBytes = rawData
        serverExpectedCommitment = matchedCommitment.commitment

        let pair = domain.makeKeyPair()
        localKeyPair = (pair.0, pair.1)

        var serverInit = Securegcm_Ukey2ServerInit()
        serverInit.version = Self.expectedVersion
        serverInit.random = try Data.secureRandomBytes(count: Self.requiredNonceLength)
        serverInit.handshakeCipher = .p256Sha512
        serverInit.publicKey = try Self.encodeP256PublicKey(pair.0).serializedData()

        var msg = Securegcm_Ukey2Message()
        msg.messageType = .serverInit
        msg.messageData = try serverInit.serializedData()
        let encodedServerInit = try msg.serializedData()

        serverInitBytes = encodedServerInit
        state = .serverSentInit
        return encodedServerInit
    }

    func processClientFinished(_ rawData: Data) throws -> UKEY2Result {
        guard role == .server, state == .serverSentInit else {
            throw QuickShareCoreError.ukey2Error("Invalid UKEY2 state for ClientFinished")
        }

        guard let expectedCommitment = serverExpectedCommitment,
              let initBytes = clientInitBytes,
              let serverBytes = serverInitBytes,
              let localPair = localKeyPair else {
            state = .failed
            throw QuickShareCoreError.ukey2Error("Missing internal server UKEY2 handshake state")
        }

        let outer: Securegcm_Ukey2Message
        do {
            outer = try Securegcm_Ukey2Message(serializedData: rawData)
        } catch {
            state = .failed
            throw QuickShareCoreError.ukey2Error("Malformed UKEY2 ClientFinished message")
        }

        guard outer.hasMessageType, outer.hasMessageData else {
            state = .failed
            throw QuickShareCoreError.ukey2Error("ClientFinished missing message_type or message_data")
        }
        guard outer.messageType == .clientFinish else {
            state = .failed
            throw QuickShareCoreError.ukey2Error("Expected CLIENT_FINISH, got \(outer.messageType)")
        }

        let digest = Data(SHA512.hash(data: rawData))
        guard Self.constantTimeEqual(digest, expectedCommitment) else {
            state = .failed
            throw QuickShareCoreError.ukey2Error("ClientFinished commitment mismatch")
        }

        let clientFinish: Securegcm_Ukey2ClientFinished
        do {
            clientFinish = try Securegcm_Ukey2ClientFinished(serializedData: outer.messageData)
        } catch {
            state = .failed
            throw QuickShareCoreError.ukey2Error("Malformed Ukey2ClientFinished payload")
        }

        guard clientFinish.hasPublicKey else {
            state = .failed
            throw QuickShareCoreError.ukey2Error("ClientFinished missing public_key")
        }

        let genericKey = try Securemessage_GenericPublicKey(serializedData: clientFinish.publicKey)
        let peerKey = try Self.decodeP256PublicKey(genericKey, domain: domain)

        let transcript = initBytes + serverBytes
        let result = try Self.deriveSessionKeys(
            role: .server,
            localPrivateKey: localPair.privateKey,
            peerPublicKey: peerKey,
            transcript: transcript
        )

        state = .completed
        return result
    }

    // MARK: - P-256 Coordinates & Derivations

    static func encodeP256PublicKey(_ publicKey: ECPublicKey) -> Securemessage_GenericPublicKey {
        var ecKey = Securemessage_EcP256PublicKey()
        ecKey.x = Data(publicKey.w.x.asSignedBytes())
        ecKey.y = Data(publicKey.w.y.asSignedBytes())

        var generic = Securemessage_GenericPublicKey()
        generic.type = .ecP256
        generic.ecP256PublicKey = ecKey
        return generic
    }

    static func decodeP256PublicKey(_ generic: Securemessage_GenericPublicKey, domain: Domain = Domain.instance(curve: .EC256r1)) throws -> ECPublicKey {
        guard generic.hasType, generic.type == .ecP256, generic.hasEcP256PublicKey else {
            throw QuickShareCoreError.ukey2Error("Missing or non-P256 public key")
        }
        let ec = generic.ecP256PublicKey
        guard ec.hasX, ec.hasY else {
            throw QuickShareCoreError.ukey2Error("Missing P-256 X/Y coordinates")
        }

        let xInt = try decodePositiveTwosComplement(ec.x, prime: domain.p, label: "x")
        let yInt = try decodePositiveTwosComplement(ec.y, prime: domain.p, label: "y")
        let point = Point(xInt, yInt)

        do {
            return try ECPublicKey(domain: domain, w: point)
        } catch {
            throw QuickShareCoreError.ukey2Error("Point is not on NIST P-256 curve")
        }
    }

    static func decodePositiveTwosComplement(_ data: Data, prime: BInt, label: String) throws -> BInt {
        let bytes = [UInt8](data)
        guard !bytes.isEmpty, bytes.count <= 33 else {
            throw QuickShareCoreError.ukey2Error("Invalid \(label) coordinate length (\(bytes.count))")
        }
        // Two's complement sign bit must be 0 (non-negative).
        guard (bytes[0] & 0x80) == 0 else {
            throw QuickShareCoreError.ukey2Error("Negative two's-complement \(label) coordinate")
        }
        if bytes.count == 33, bytes[0] != 0x00 {
            throw QuickShareCoreError.ukey2Error("Oversized \(label) coordinate")
        }
        let value = BInt(magnitude: bytes)
        guard value > BInt.ZERO, value < prime else {
            throw QuickShareCoreError.ukey2Error("Out-of-range P-256 \(label) coordinate")
        }
        return value
    }

    static func deriveSessionKeys(
        role: UKEY2Role,
        localPrivateKey: ECPrivateKey,
        peerPublicKey: ECPublicKey,
        transcript: Data
    ) throws -> UKEY2Result {
        let sharedPoint: Point
        do {
            sharedPoint = try localPrivateKey.domain.multiplyPoint(peerPublicKey.w, localPrivateKey.s)
        } catch {
            throw QuickShareCoreError.ukey2Error("ECDH key agreement failed: \(error.localizedDescription)")
        }
        guard !sharedPoint.infinity else {
            throw QuickShareCoreError.ukey2Error("ECDH shared secret produced point at infinity")
        }

        // Pad raw ECDH X-coordinate to fixed 32 bytes matching Java KeyAgreement / OpenSSL / CryptoKit
        let rawDHS = Data(sharedPoint.x.asMagnitudeBytes()).leftPadded(toByteCount: 32)
        return deriveKeys(role: role, rawDHS: rawDHS, transcript: transcript)
    }

    /// Pure deterministic key derivation from raw 32-byte ECDH shared secret and UKEY2 transcript (`M1 || M2`).
    static func deriveKeys(role: UKEY2Role, rawDHS: Data, transcript: Data) -> UKEY2Result {
        let shaSecret = Data(SHA256.hash(data: rawDHS))
        let ikm = SymmetricKey(data: shaSecret)

        let authKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: ikm,
            salt: Data("UKEY2 v1 auth".utf8),
            info: transcript,
            outputByteCount: 32
        )
        let nextSecret = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: ikm,
            salt: Data("UKEY2 v1 next".utf8),
            info: transcript,
            outputByteCount: 32
        )

        let d2dSalt = Data([
            0x82, 0xAA, 0x55, 0xA0, 0xD3, 0x97, 0xF8, 0x83,
            0x46, 0xCA, 0x1C, 0xEE, 0x8D, 0x39, 0x09, 0xB9,
            0x5F, 0x13, 0xFA, 0x7D, 0xEB, 0x1D, 0x4A, 0xB3,
            0x83, 0x76, 0xB8, 0x25, 0x6D, 0xA8, 0x55, 0x10
        ])
        let d2dClientKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: nextSecret,
            salt: d2dSalt,
            info: Data("client".utf8),
            outputByteCount: 32
        )
        let d2dServerKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: nextSecret,
            salt: d2dSalt,
            info: Data("server".utf8),
            outputByteCount: 32
        )

        let smsgSalt = Data(SHA256.hash(data: Data("SecureMessage".utf8)))
        let encInfo = Data("ENC:2".utf8)
        let sigInfo = Data("SIG:1".utf8)

        let clientEncKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: d2dClientKey,
            salt: smsgSalt,
            info: encInfo,
            outputByteCount: 32
        ).rawDataRepresentation
        let clientSigKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: d2dClientKey,
            salt: smsgSalt,
            info: sigInfo,
            outputByteCount: 32
        )
        let serverEncKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: d2dServerKey,
            salt: smsgSalt,
            info: encInfo,
            outputByteCount: 32
        ).rawDataRepresentation
        let serverSigKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: d2dServerKey,
            salt: smsgSalt,
            info: sigInfo,
            outputByteCount: 32
        )

        let pin = pinCode(fromAuthKey: authKey)
        switch role {
        case .server:
            return UKEY2Result(
                authKey: authKey,
                pinCode: pin,
                nextSecret: nextSecret,
                encryptKey: serverEncKey,
                sendHmacKey: serverSigKey,
                decryptKey: clientEncKey,
                recvHmacKey: clientSigKey
            )
        case .client:
            return UKEY2Result(
                authKey: authKey,
                pinCode: pin,
                nextSecret: nextSecret,
                encryptKey: clientEncKey,
                sendHmacKey: clientSigKey,
                decryptKey: serverEncKey,
                recvHmacKey: serverSigKey
            )
        }
    }

    /// Nearby Share 4-digit PIN derivation using signed-byte arithmetic mod 9973.
    public static func pinCode(fromAuthKey authKey: SymmetricKey) -> String {
        let bytes = authKey.rawDataRepresentation
        var hash = 0
        var multiplier = 1
        for rawByte in bytes {
            let signedByte = Int(Int8(bitPattern: rawByte))
            hash = (hash + signedByte * multiplier) % 9973
            multiplier = (multiplier * 31) % 9973
        }
        return String(format: "%04d", abs(hash))
    }

    private func makeAlert(_ type: Securegcm_Ukey2Alert.AlertType, message: String) -> UKEY2AlertPayload {
        var alert = Securegcm_Ukey2Alert()
        alert.type = type
        alert.errorMessage = message
        var outer = Securegcm_Ukey2Message()
        outer.messageType = .alert
        outer.messageData = (try? alert.serializedData()) ?? Data()
        return UKEY2AlertPayload(alertType: type, message: message, serializedAlertMessage: try? outer.serializedData())
    }

    private static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(lhs, rhs) {
            diff |= (a ^ b)
        }
        return diff == 0
    }
}

extension SymmetricKey {
    var rawDataRepresentation: Data {
        withUnsafeBytes { Data(bytes: $0.baseAddress!, count: $0.count) }
    }
}
