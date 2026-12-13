import Foundation
import Security

extension Data {
    /// Encodes data using URL-safe Base64 without trailing `=` padding, matching Quick Share DNS-SD conventions.
    public func quickShareURLSafeBase64EncodedString() -> String {
        let base64 = self.base64EncodedString()
        var out = String()
        out.reserveCapacity(base64.count)
        for ch in base64 {
            switch ch {
            case "+": out.append("-")
            case "/": out.append("_")
            case "=": continue
            default: out.append(ch)
            }
        }
        return out
    }

    /// Strictly decodes URL-safe (or unpadded URL-safe) Base64 data. Rejects invalid padding lengths or characters.
    public static func fromQuickShareURLSafeBase64(_ encoded: String) -> Data? {
        guard !encoded.isEmpty else { return nil }
        let remainder = encoded.count % 4
        if remainder == 1 {
            return nil
        }
        var standard = String()
        standard.reserveCapacity(encoded.count + 2)
        for ch in encoded {
            switch ch {
            case "-": standard.append("+")
            case "_": standard.append("/")
            default: standard.append(ch)
            }
        }
        if remainder == 2 {
            standard.append("==")
        } else if remainder == 3 {
            standard.append("=")
        }
        return Data(base64Encoded: standard)
    }

    static func secureRandomBytes(count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        guard status == errSecSuccess else {
            throw QuickShareCoreError.cryptographicError("SecRandomCopyBytes failed with status \(status)")
        }
        return Data(bytes)
    }

    func leftPadded(toByteCount length: Int) -> Data {
        if count >= length {
            return count == length ? self : self.suffix(length)
        }
        return Data(repeating: 0, count: length - count) + self
    }
}

/// Decoded Quick Share TXT (`n`) / `ConnectionRequestFrame.endpoint_info` record.
public struct QuickShareEndpointInfo: Sendable, Equatable {
    public let version: UInt8
    public let isHidden: Bool
    public let deviceType: QuickShareDeviceType
    public let reservedBit: UInt8
    public let metadata16Bytes: Data
    public let name: String?
    public let qrCodeData: Data?
    public let vendorID: QuickShareVendorID?

    /// Maximum raw byte length whose unpadded URL-safe Base64 fits within a single 255-byte DNS TXT string ("n=" + 252 chars = 254 bytes).
    public static let maxTXTRawByteCount = 189
    /// Longest device name (UTF-8 bytes) Android accepts from a sender. Newer
    /// Quick Share receivers drop the connection right after the connection
    /// response when the sender's name is longer: 32 bytes passes, 33 fails.
    public static let maxDeviceNameByteCount = 32
    public static let serviceType = "_FC9F5ED42C8A._tcp."
    public static let serviceTypeWithoutTrailingDot = "_FC9F5ED42C8A._tcp"
    public static let pcpByte: UInt8 = 0x23
    public static let serviceIDHash: [UInt8] = [0xFC, 0x9F, 0x5E]
    private static let maxTLVCount = 32

    public init(
        version: UInt8 = 0,
        isHidden: Bool = false,
        deviceType: QuickShareDeviceType = .laptop,
        reservedBit: UInt8 = 0,
        metadata16Bytes: Data? = nil,
        name: String?,
        qrCodeData: Data? = nil,
        vendorID: QuickShareVendorID? = nil
    ) throws {
        self.version = version & 0x07
        self.isHidden = isHidden
        self.deviceType = deviceType
        self.reservedBit = reservedBit & 0x01
        if let meta = metadata16Bytes {
            guard meta.count == 16 else {
                throw QuickShareCoreError.invalidEndpointInfo("Metadata block must be exactly 16 bytes, got \(meta.count)")
            }
            self.metadata16Bytes = meta
        } else {
            self.metadata16Bytes = try Data.secureRandomBytes(count: 16)
        }
        self.name = name
        self.qrCodeData = qrCodeData
        self.vendorID = vendorID
    }

    public init(data: Data) throws {
        guard data.count >= 17 else {
            throw QuickShareCoreError.invalidEndpointInfo("Endpoint info too short (\(data.count) bytes)")
        }

        let flags = data[data.startIndex]
        let version = (flags >> 5) & 0x07
        let isHidden = (flags & 0x10) != 0
        // DeviceType spans bits 3...1 (mask 0x0E)
        let rawDeviceType = Int((flags >> 1) & 0x07)
        let reservedBit = flags & 0x01

        let metaStart = data.index(data.startIndex, offsetBy: 1)
        let metaEnd = data.index(metaStart, offsetBy: 16)
        let metadata16Bytes = Data(data[metaStart..<metaEnd])

        var offset = 17
        let parsedName: String?
        if !isHidden {
            guard data.count >= 18 else {
                throw QuickShareCoreError.invalidEndpointInfo("Visible endpoint missing name length byte")
            }
            let nameLen = Int(data[data.index(data.startIndex, offsetBy: 17)])
            offset = 18
            guard data.count - offset >= nameLen else {
                throw QuickShareCoreError.invalidEndpointInfo("Truncated device name (declared \(nameLen), remaining \(data.count - offset))")
            }
            let nameSlice = data[data.index(data.startIndex, offsetBy: offset)..<data.index(data.startIndex, offsetBy: offset + nameLen)]
            guard let utf8Name = String(data: nameSlice, encoding: .utf8) else {
                throw QuickShareCoreError.invalidEndpointInfo("Device name is not valid UTF-8")
            }
            parsedName = utf8Name
            offset += nameLen
        } else {
            parsedName = nil
        }

        var qrData: Data?
        var vendorID: QuickShareVendorID?
        var tlvCount = 0

        while offset < data.count {
            tlvCount += 1
            guard tlvCount <= Self.maxTLVCount else {
                throw QuickShareCoreError.invalidEndpointInfo("Too many TLV records")
            }
            guard data.count - offset >= 2 else {
                throw QuickShareCoreError.invalidEndpointInfo("Truncated TLV header at offset \(offset)")
            }
            let typeByte = data[data.index(data.startIndex, offsetBy: offset)]
            let length = Int(data[data.index(data.startIndex, offsetBy: offset + 1)])
            offset += 2

            guard data.count - offset >= length else {
                throw QuickShareCoreError.invalidEndpointInfo("TLV type \(typeByte) declares \(length) bytes, only \(data.count - offset) remain")
            }
            let valStart = data.index(data.startIndex, offsetBy: offset)
            let valEnd = data.index(valStart, offsetBy: length)
            let value = Data(data[valStart..<valEnd])
            offset += length

            switch typeByte {
            case 1:
                if qrData == nil {
                    qrData = value
                }
            case 2:
                if let first = value.first {
                    vendorID = QuickShareVendorID(rawValue: first)
                }
            default:
                break
            }
        }

        self.version = version
        self.isHidden = isHidden
        self.deviceType = QuickShareDeviceType(rawWireValue: rawDeviceType)
        self.reservedBit = reservedBit
        self.metadata16Bytes = metadata16Bytes
        self.name = parsedName
        self.qrCodeData = qrData
        self.vendorID = vendorID
    }

    /// Serializes endpoint info, bounding total length and truncating UTF-8 device name cleanly along character boundaries.
    public func serialize(forTXTRecord: Bool = true) throws -> Data {
        var tlvs = Data()
        if let qr = qrCodeData {
            guard qr.count <= 255 else {
                throw QuickShareCoreError.invalidEndpointInfo("QR TLV exceeds 255 bytes")
            }
            tlvs.append(1)
            tlvs.append(UInt8(qr.count))
            tlvs.append(qr)
        }
        if let vendor = vendorID {
            tlvs.append(2)
            tlvs.append(1)
            tlvs.append(vendor.rawValue)
        }

        let flags = UInt8(((version & 0x07) << 5)
            | (isHidden ? 0x10 : 0x00)
            | ((UInt8(deviceType.rawValue) & 0x07) << 1)
            | (reservedBit & 0x01))

        var out = Data()
        out.append(flags)
        out.append(metadata16Bytes)

        if !isHidden {
            let rawName = name ?? "Mac"
            let maxBytesForTXT = Self.maxTXTRawByteCount - 18 - tlvs.count
            let maxNameBytes = forTXTRecord
                ? max(0, min(Self.maxDeviceNameByteCount, maxBytesForTXT))
                : Self.maxDeviceNameByteCount

            let boundedName = Self.truncateUTF8PreservingBoundaries(rawName, maxBytes: maxNameBytes)
            let nameData = Data(boundedName.utf8)
            out.append(UInt8(nameData.count))
            out.append(nameData)
        }

        out.append(tlvs)

        if forTXTRecord {
            let encodedLength = out.quickShareURLSafeBase64EncodedString().utf8.count
            guard 2 + encodedLength <= 255 else {
                throw QuickShareCoreError.invalidEndpointInfo("Encoded TXT 'n' record exceeds 255 DNS bytes (\(2 + encodedLength))")
            }
        }
        return out
    }

    public static func truncateUTF8PreservingBoundaries(_ input: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        if input.utf8.count <= maxBytes {
            return input
        }
        var result = ""
        result.reserveCapacity(min(input.count, maxBytes))
        var usedBytes = 0
        for char in input {
            let charBytes = char.utf8.count
            if usedBytes + charBytes > maxBytes {
                break
            }
            result.append(char)
            usedBytes += charBytes
        }
        return result
    }
}

public enum EndpointInfoCodec {
    private static let endpointAlphabet: [UInt8] = Array("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ".utf8)

    public static func generateEndpointID() -> String {
        var rng = SystemRandomNumberGenerator()
        let bytes = (0..<4).map { _ in
            endpointAlphabet[Int.random(in: 0..<endpointAlphabet.count, using: &rng)]
        }
        return String(bytes: bytes, encoding: .ascii) ?? "ABCD"
    }

    public static func encodeServiceName(endpointID: String) throws -> String {
        let idBytes = Array(endpointID.utf8)
        guard idBytes.count == 4, idBytes.allSatisfy(isASCIIAlphanumeric) else {
            throw QuickShareCoreError.invalidEndpointInfo("Endpoint ID must be 4 ASCII alphanumeric characters")
        }
        let rawBytes: [UInt8] = [
            QuickShareEndpointInfo.pcpByte,
            idBytes[0], idBytes[1], idBytes[2], idBytes[3],
            QuickShareEndpointInfo.serviceIDHash[0],
            QuickShareEndpointInfo.serviceIDHash[1],
            QuickShareEndpointInfo.serviceIDHash[2],
            0x00, 0x00
        ]
        return Data(rawBytes).quickShareURLSafeBase64EncodedString()
    }

    public static func decodeServiceName(_ serviceName: String) -> String? {
        guard !serviceName.isEmpty, serviceName.count <= 64,
              let data = Data.fromQuickShareURLSafeBase64(serviceName),
              data.count >= 10 else {
            return nil
        }
        guard data[0] == QuickShareEndpointInfo.pcpByte else {
            return nil
        }
        let idSlice = data[1..<5]
        guard idSlice.allSatisfy(isASCIIAlphanumeric),
              let endpointID = String(bytes: idSlice, encoding: .ascii) else {
            return nil
        }
        guard data[5] == QuickShareEndpointInfo.serviceIDHash[0],
              data[6] == QuickShareEndpointInfo.serviceIDHash[1],
              data[7] == QuickShareEndpointInfo.serviceIDHash[2] else {
            return nil
        }
        return endpointID
    }

    private static func isASCIIAlphanumeric(_ byte: UInt8) -> Bool {
        (byte >= 48 && byte <= 57)   // 0-9
            || (byte >= 65 && byte <= 90)  // A-Z
            || (byte >= 97 && byte <= 122) // a-z
    }
}
