import Foundation

/// Sliding-window throughput meter. Cheap to sample many times per second and
/// used to render "MB/s" without jittering.
public struct RateMeter: Sendable {
    private struct Sample: Sendable {
        var timestamp: Date
        var bytes: Int64
    }

    private var samples: [Sample] = []
    private let window: TimeInterval

    public init(window: TimeInterval = 3) {
        self.window = max(0.5, window)
    }

    public mutating func record(bytes: Int64, at date: Date = Date()) {
        guard bytes != 0 else { return }
        samples.append(Sample(timestamp: date, bytes: bytes))
        prune(now: date)
    }

    public func bytesPerSecond(at date: Date = Date()) -> Double {
        let threshold = date.addingTimeInterval(-window)
        let relevant = samples.filter { $0.timestamp >= threshold }
        guard let first = relevant.first else { return 0 }
        let elapsed = max(0.001, date.timeIntervalSince(first.timestamp))
        let total = relevant.reduce(Int64(0)) { $0 + $1.bytes }
        return Double(total) / elapsed
    }

    public mutating func reset() {
        samples.removeAll(keepingCapacity: true)
    }

    private mutating func prune(now: Date) {
        let threshold = now.addingTimeInterval(-window * 2)
        if samples.count > 256 {
            samples.removeAll { $0.timestamp < threshold }
        }
    }
}

public enum ByteFormatter {
    private static let units = ["B", "KB", "MB", "GB", "TB"]

    public static func string(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "0 B" }
        var value = Double(bytes)
        var index = 0
        while value >= 1024 && index < units.count - 1 {
            value /= 1024
            index += 1
        }
        if index == 0 {
            return "\(Int(value)) \(units[index])"
        }
        let decimals = value >= 100 ? 0 : 1
        return String(format: "%.\(decimals)f", value) + " " + units[index]
    }

    public static func speed(_ bytesPerSecond: Double) -> String {
        guard bytesPerSecond > 0.5 else { return "—" }
        return string(Int64(bytesPerSecond)) + "/s"
    }
}

public enum DurationFormatter {
    public static func string(seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 1 else { return "—" }
        let total = Int(seconds.rounded())
        if total < 60 { return "\(total) 秒" }
        let minutes = total / 60
        if minutes < 60 {
            let remainder = total % 60
            return remainder == 0 ? "\(minutes) 分" : "\(minutes) 分 \(remainder) 秒"
        }
        let hours = minutes / 60
        return "\(hours) 时 \(minutes % 60) 分"
    }
}
