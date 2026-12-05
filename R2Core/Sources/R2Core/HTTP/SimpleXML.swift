import Foundation

/// Minimal XML reader for the handful of fixed S3 response shapes we consume.
/// Deliberately avoids XMLParser so behaviour is identical on every platform
/// and no entity-expansion surprises exist.
public enum SimpleXML {
    public static func firstValue(_ xml: String, tag: String) -> String? {
        values(xml, tag: tag).first
    }

    public static func values(_ xml: String, tag: String) -> [String] {
        blocks(xml, tag: tag).map { stripTags($0) }
    }

    /// Returns the inner content of every `<tag ...>…</tag>` occurrence.
    public static func blocks(_ xml: String, tag: String) -> [String] {
        let escapedTag = NSRegularExpression.escapedPattern(for: tag)
        let pattern = "<(?:[A-Za-z0-9_.\\-]+:)?\(escapedTag)(?:\\s[^>]*)?>(.*?)</(?:[A-Za-z0-9_.\\-]+:)?\(escapedTag)>"
        guard let regex = try? NSRegularExpression(
            pattern: pattern,
            options: [.dotMatchesLineSeparators]
        ) else { return [] }

        let range = NSRange(xml.startIndex..<xml.endIndex, in: xml)
        let matches = regex.matches(in: xml, options: [], range: range)
        return matches.compactMap { match in
            guard match.numberOfRanges > 1,
                  let inner = Range(match.range(at: 1), in: xml) else { return nil }
            return String(xml[inner])
        }
    }

    /// Reads text directly from an element, unwrapping CDATA when present.
    public static func stripTags(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("<![CDATA[") {
            text = String(text.dropFirst("<![CDATA[".count))
            if text.hasSuffix("]]>") { text = String(text.dropLast(3)) }
        }
        return unescape(text).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func unescape(_ value: String) -> String {
        guard value.contains("&") else { return value }
        var result = value
        let replacements = [
            ("&lt;", "<"),
            ("&gt;", ">"),
            ("&quot;", "\""),
            ("&apos;", "'"),
            ("&#39;", "'"),
            ("&amp;", "&")
        ]
        for (entity, character) in replacements {
            result = result.replacingOccurrences(of: entity, with: character)
        }
        return result
    }

    /// Normalizes an ETag to its quoted form, which S3 expects on complete.
    public static func quotedETag(_ etag: String) -> String {
        let trimmed = etag.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("\"") && trimmed.hasSuffix("\"") { return trimmed }
        return "\"\(trimmed)\""
    }

    public static func unquotedETag(_ etag: String?) -> String? {
        guard let etag else { return nil }
        return etag.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
    }
}
