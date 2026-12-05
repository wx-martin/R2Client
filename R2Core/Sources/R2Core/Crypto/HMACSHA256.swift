import Foundation

public enum HMACSHA256 {
    private static let blockSize = 64

    public static func authenticate(key: [UInt8], data: [UInt8]) -> [UInt8] {
        var normalized = key
        if normalized.count > blockSize {
            normalized = SHA256.hash(normalized)
        }
        if normalized.count < blockSize {
            normalized.append(contentsOf: [UInt8](repeating: 0, count: blockSize - normalized.count))
        }

        var outer = [UInt8](repeating: 0, count: blockSize)
        var inner = [UInt8](repeating: 0, count: blockSize)
        for i in 0..<blockSize {
            outer[i] = normalized[i] ^ 0x5C
            inner[i] = normalized[i] ^ 0x36
        }

        let innerDigest = SHA256.hash(inner + data)
        return SHA256.hash(outer + innerDigest)
    }

    public static func authenticate(key: String, data: String) -> [UInt8] {
        authenticate(key: Array(key.utf8), data: Array(data.utf8))
    }
}
