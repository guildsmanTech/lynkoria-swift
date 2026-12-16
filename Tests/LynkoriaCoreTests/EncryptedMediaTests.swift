import Foundation
import XCTest
@testable import LynkoriaCore

final class EncryptedMediaTests: XCTestCase {
    func testSharedVector() throws {
#if canImport(CryptoKit)
        struct Vector: Decodable {
            let path: String
            let plain, key, iv, ciphertext: Data
        }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "encrypted-media-v1", withExtension: "json", subdirectory: "Fixtures"))
        let bytes = try Data(contentsOf: url)
        let value = try JSONDecoder().decode(Vector.self, from: bytes)
        func open(_ path: String, _ bytes: Data) throws -> Data {
            try EncryptedMedia.open(path: path, key: value.key, iv: value.iv, size: value.plain.count, ciphertext: bytes)
        }
        XCTAssertEqual(try open(value.path, value.ciphertext), value.plain)
        XCTAssertThrowsError(try open(value.path + "/other", value.ciphertext))
        var changed = value.ciphertext
        changed[0] ^= 1
        XCTAssertThrowsError(try open(value.path, changed))
        XCTAssertThrowsError(try open(value.path, Data(changed.dropLast())))
        let file = try EncryptedMedia.seal(path: value.path, plaintext: value.plain)
        XCTAssertNotEqual(file.key, try EncryptedMedia.seal(path: value.path, plaintext: value.plain).key)
        XCTAssertEqual(try EncryptedMedia.open(path: value.path, key: file.key, iv: file.iv,
                                              size: value.plain.count, ciphertext: file.ciphertext), value.plain)
#else
        throw XCTSkip("EncryptedMedia requires Apple CryptoKit")
#endif
    }
}
