// CarLife handshake crypto: MD5 challenge answer, RSA session-key exchange and
// optional AES/ECB content encryption.

import CommonCrypto
import CryptoKit
import Foundation
import Security

enum CarLifeCryptoError: Error, Equatable {
    case unexpectedPhase
    case unsupportedAuthChallenge
    case invalidPublicKey
    case cipherFailed
}

struct CarLifeDeviceInfo: Equatable {
    var brand = "OpenXPlay"
    var model = "XingGe"
    var sdk = "1"
    var os = "iOS"
    /// Real iOS release supplied by the UI host, used in EA MD_INFO field 36.
    var systemVersion = "unknown"
    /// MD_INFO field 13. CarlifeDeviceInfoProto declares `optional string manufacturer = 13`.
    /// The Honda-verified native reference sends it
    /// (Carlife_on_box tools/boot_native NativeSessionProtocol.java:84); it is not part of
    /// the phone-verification digest, which uses only brand/model/sdk
    /// (NativePhoneVerification.java:24), so adding it cannot invalidate an in-flight answer.
    var manufacturer = "Apple"
    /// MD_INFO field 21, `optional int32 sdk_int = 21`. The reference sends it as an int
    /// alongside the string sdk (NativeSessionProtocol.java:86), and carone's Pb.deviceInfo
    /// independently requires it (Pb.kt:188-189).
    var sdkInt: Int64 = 26
    /// MD_INFO field 24, `carlifeversion`. carone records that omitting it makes the phone
    /// answer 0x1004b {1:0} and close the channel after ~11 s (Pb.kt:172). The reference sends
    /// "native-interop-1"; a real CarLife build string is accepted by both readers.
    var carlifeVersion = "native-interop-1"
}

final class CarLifeCrypto {
    private var sessionKey: [UInt8]?
    private(set) var active = false

    /// Uses the nonce (second semicolon component), not trailing challenge components.
    /// The reference JNI implementation hashes modified UTF-8, including UTF-16 surrogates.
    static func authenticate(info: CarLifeDeviceInfo, challenge: String) throws -> String {
        let parts = challenge.split(separator: ";", omittingEmptySubsequences: false)
        guard parts.count >= 2, parts[0] == "2.0", !parts[1].isEmpty else {
            throw CarLifeCryptoError.unsupportedAuthChallenge
        }
        let text = "CARLIFE" + info.brand + info.model + info.sdk + String(parts[1])
        var bytes = Data()
        for code in text.utf16 {
            if code > 0 && code < 128 { bytes.append(UInt8(code)) }
            else if code < 2048 {
                bytes.append(UInt8(0xc0 | (code >> 6)))
                bytes.append(UInt8(0x80 | (code & 63)))
            } else {
                bytes.append(UInt8(0xe0 | (code >> 12)))
                bytes.append(UInt8(0x80 | ((code >> 6) & 63)))
                bytes.append(UInt8(0x80 | (code & 63)))
            }
        }
        return Insecure.MD5.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    /// Encrypts a fresh 16-byte AES key with the head unit's RSA public key.
    func negotiate(publicKey base64: String) throws -> String {
        guard let spki = Data(base64Encoded: base64),
              let pkcs1 = CarLifeRSA.pkcs1(fromSubjectPublicKeyInfo: spki),
              let key = CarLifeRSA.publicKey(fromPKCS1: pkcs1) else {
            throw CarLifeCryptoError.invalidPublicKey
        }
        var fresh = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, fresh.count, &fresh) == errSecSuccess else {
            throw CarLifeCryptoError.cipherFailed
        }
        var error: Unmanaged<CFError>?
        guard let encrypted = SecKeyCreateEncryptedData(
            key, .rsaEncryptionPKCS1, Data(fresh) as CFData, &error
        ) as Data? else {
            throw CarLifeCryptoError.cipherFailed
        }
        sessionKey = fresh
        return encrypted.base64EncodedString()
    }

    func activate() throws {
        guard sessionKey != nil else { throw CarLifeCryptoError.unexpectedPhase }
        active = true
    }

    /// Message 98305 is never encrypted; every other payload is while encryption is active.
    func transform(_ message: CarLifeMessage, encrypt: Bool) throws -> CarLifeMessage {
        guard active, message.id != 98305, !message.payload.isEmpty, let sessionKey else {
            return message
        }
        let processed = try CarLifeAES.ecb(
            message.payload, key: sessionKey, encrypt: encrypt
        )
        return CarLifeMessage(
            channel: message.channel, id: message.id, payload: processed,
            controlChannel: message.controlChannel,
            controlSubtype: message.controlSubtype,
            timestamp: message.timestamp
        )
    }
}

/// AES-128 in ECB mode with PKCS#7 padding, matching the reference receiver.
enum CarLifeAES {
    static func ecb(_ data: Data, key: [UInt8], encrypt: Bool) throws -> Data {
        let blockSize = kCCBlockSizeAES128
        let padded: Data
        if encrypt {
            let padding = blockSize - (data.count % blockSize)
            var out = data
            out.append(contentsOf: [UInt8](repeating: UInt8(padding), count: padding))
            padded = out
        } else {
            guard data.count > 0, data.count % blockSize == 0 else {
                throw CarLifeCryptoError.cipherFailed
            }
            padded = data
        }
        var output = [UInt8](repeating: 0, count: padded.count + blockSize)
        var moved = 0
        let status = padded.withUnsafeBytes { input -> CCCryptorStatus in
            CCCrypt(
                CCOperation(encrypt ? kCCEncrypt : kCCDecrypt),
                CCAlgorithm(kCCAlgorithmAES),
                CCOptions(kCCOptionECBMode),
                key, key.count,
                nil,
                input.bindMemory(to: UInt8.self).baseAddress, padded.count,
                &output, output.count,
                &moved
            )
        }
        guard status == kCCSuccess else { throw CarLifeCryptoError.cipherFailed }
        var result = Data(output.prefix(moved))
        if !encrypt {
            guard let last = result.last, Int(last) >= 1, Int(last) <= blockSize,
                  result.count >= Int(last) else {
                throw CarLifeCryptoError.cipherFailed
            }
            result.removeLast(Int(last))
        }
        return result
    }
}

/// Minimal DER handling for the RSA public key the head unit sends as SubjectPublicKeyInfo.
enum CarLifeRSA {
    static func publicKey(fromPKCS1 pkcs1: Data) -> SecKey? {
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
        ]
        return SecKeyCreateWithData(pkcs1 as CFData, attributes as CFDictionary, nil)
    }

    /// Extracts the PKCS#1 RSAPublicKey from an X.509 SubjectPublicKeyInfo wrapper.
    static func pkcs1(fromSubjectPublicKeyInfo spki: Data) -> Data? {
        var reader = DERReader(spki)
        guard var outer = reader.sequence() else { return nil }
        guard outer.sequence() != nil else { return nil }
        guard let bitString = outer.bitString() else { return nil }
        return bitString
    }
}

/// Just enough DER to walk an SPKI structure.
struct DERReader {
    private let bytes: [UInt8]
    private var offset = 0

    init(_ data: Data) { bytes = [UInt8](data) }

    mutating func sequence() -> DERReader? {
        guard let content = read(tag: 0x30) else { return nil }
        return DERReader(content)
    }

    mutating func bitString() -> Data? {
        guard let content = read(tag: 0x03), content.count > 1 else { return nil }
        // The first byte counts unused trailing bits and is always zero here.
        return content.dropFirst()
    }

    private mutating func read(tag expected: UInt8) -> Data? {
        guard offset < bytes.count, bytes[offset] == expected else { return nil }
        offset += 1
        guard offset < bytes.count else { return nil }
        var length = Int(bytes[offset])
        offset += 1
        if length & 0x80 != 0 {
            let count = length & 0x7f
            guard count > 0, count <= 4, offset + count <= bytes.count else { return nil }
            length = 0
            for _ in 0..<count {
                length = (length << 8) | Int(bytes[offset])
                offset += 1
            }
        }
        guard length >= 0, offset + length <= bytes.count else { return nil }
        defer { offset += length }
        return Data(bytes[offset..<offset + length])
    }
}
