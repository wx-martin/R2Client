import Foundation

/// Lowercase hexadecimal codec. Kept dependency-free so the crypto layer
/// builds identically on Apple platforms, Linux and Windows.
public enum Hex {
    private static let table: [Character] = [
        "0", "1", "2", "3", "4", "5", "6", "7",
        "8", "9", "a", "b", "c", "d", "e", "f"
    ]

    public static func encode(_ bytes: [UInt8]) -> String {
        var out = String()
        out.reserveCapacity(bytes.count * 2)
        for byte in bytes {
            out.append(table[Int(byte >> 4)])
            out.append(table[Int(byte & 0x0F)])
        }
        return out
    }

    public static func encode(_ data: Data) -> String {
        encode([UInt8](data))
    }
}
