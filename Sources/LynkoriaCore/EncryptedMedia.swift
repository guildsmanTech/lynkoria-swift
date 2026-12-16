#if canImport(CryptoKit)
import CryptoKit
import Foundation

/// V1 file bytes. Upload only ciphertext. Key and IV belong in an authenticated MLS payload.
public struct EncryptedMedia: Sendable, CustomDebugStringConvertible {
    public let ciphertext: Data
    public let key: Data
    public let iv: Data
    public var debugDescription: String { "EncryptedMedia(redacted)" }

    private static let maxBytes = 20 * 1024 * 1024

    public enum Failure: Error { case invalidMetadata }

    /// Create one fresh key and nonce per file. Never log or persist the returned key.
    public static func seal(path: String, plaintext: Data) throws -> Self {
        guard !path.isEmpty, (1...maxBytes).contains(plaintext.count) else { throw Failure.invalidMetadata }
        let key = SymmetricKey(size: .bits256)
        let box = try AES.GCM.seal(plaintext, using: key, authenticating: Data(path.utf8))
        return Self(
            ciphertext: box.ciphertext + box.tag,
            key: key.withUnsafeBytes { Data($0) },
            iv: box.nonce.withUnsafeBytes { Data($0) }
        )
    }

    /// Use the locally expected path and key, IV and original length from verified message metadata.
    public static func open(path: String, key: Data, iv: Data, size: Int, ciphertext: Data) throws -> Data {
        guard !path.isEmpty, key.count == 32, iv.count == 12,
              (1...maxBytes).contains(size), ciphertext.count == size + 16 else {
            throw Failure.invalidMetadata
        }
        let box = try AES.GCM.SealedBox(
            nonce: AES.GCM.Nonce(data: iv),
            ciphertext: ciphertext.prefix(size),
            tag: ciphertext.suffix(16)
        )
        return try AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: Data(path.utf8))
    }
}
#endif
