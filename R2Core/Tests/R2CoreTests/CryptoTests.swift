import XCTest
@testable import R2Core

final class CryptoTests: XCTestCase {
    // Vectors independently produced by scripts/verify_vectors.py (Python stdlib).
    func testSHA256KnownVectors() {
        let cases: [(String, String)] = [
            ("", "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
            ("abc", "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"),
            ("hello world", "b94d27b9934d3e08a52e52d7da7dabfac484efe37a5380ee9088f7ace2efcde9"),
            (String(repeating: "a", count: 55),
             "9f4390f8d30c2dd92ec9f095b65e2b9ae9b0a925a5258e241c9f1e910f734318"),
            (String(repeating: "a", count: 56),
             "b35439a4ac6f0948b6d6f9e3c6af0f5f590ce20f1bde7090ef7970686ec6738a"),
            (String(repeating: "a", count: 64),
             "ffe054fe7ae0cb6dc65c3af9b61d5209f439851db43d0ba5997337df154668eb"),
            (String(repeating: "a", count: 65),
             "635361c48bb9eab14198e76ea8ab7f1a41685d6ad62aa9146d301d4f17eb0ae0"),
            (String(repeating: "a", count: 1000),
             "41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3")
        ]
        for (input, expected) in cases {
            XCTAssertEqual(SHA256.hashHex(input), expected, "input length \(input.count)")
        }
    }

    func testSHA256IncrementalMatchesOneShot() {
        let payload = Data((0..<10_000).map { UInt8($0 % 256) })
        let oneShot = SHA256.hashHex(payload)

        for chunkSize in [1, 7, 63, 64, 65, 1000] {
            var hasher = SHA256.Hasher()
            var offset = 0
            while offset < payload.count {
                let end = min(offset + chunkSize, payload.count)
                hasher.update(payload.subdata(in: offset..<end))
                offset = end
            }
            XCTAssertEqual(Hex.encode(hasher.finalize()), oneShot, "chunk size \(chunkSize)")
        }
    }

    func testSHA256FileHashingMatchesInMemory() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("crypto-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: url) }

        let payload = Data(repeating: 0x5A, count: 300_000)
        try payload.write(to: url)

        XCTAssertEqual(try SHA256.hashFileHex(at: url, chunkSize: 4096), SHA256.hashHex(payload))
    }

    func testHMACKnownVectors() {
        let cases: [(String, String, String)] = [
            ("key", "The quick brown fox jumps over the lazy dog",
             "f7bc83f430538424b13298e6aa6fb143ef4d59a14946175997479dbc2d1a3cd8"),
            ("", "", "b613679a0814d9ec772f95d778c35fc5ff1697c493715653c6c712144292c5ad"),
            (String(repeating: "a", count: 131), "msg",
             "4dce7686f7da56f83fdea829382fac85456745bf7490889e11e43d0c94f052d7"),
            ("mykey", "data", "9491e9e6fbeddb7ead94371e02f55ee38bc012b7249ab0409db88a6d7e77cea0")
        ]
        for (key, data, expected) in cases {
            let digest = HMACSHA256.authenticate(key: key, data: data)
            XCTAssertEqual(Hex.encode(digest), expected)
        }
    }
}
