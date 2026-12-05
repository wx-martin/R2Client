import Foundation

public enum R2Error: LocalizedError, Equatable, Sendable {
    case notConfigured
    case invalidConfiguration(String)
    case invalidURL(String)
    case fileMissing(String)
    case http(status: Int, code: String?, message: String)
    case malformedResponse(String)
    case multipartIncomplete(expected: Int, received: Int)
    case checksumMismatch(expected: String, actual: String)
    case cancelled
    case io(String)
    case unknown(String)

    public var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "尚未配置 R2 账户信息"
        case .invalidConfiguration(let detail):
            return "配置无效：\(detail)"
        case .invalidURL(let value):
            return "URL 无效：\(value)"
        case .fileMissing(let path):
            return "文件不存在：\(path)"
        case .http(let status, let code, let message):
            var text = "服务端返回 \(status)"
            if let code, !code.isEmpty { text += "（\(code)）" }
            if !message.isEmpty { text += "：\(message)" }
            return text
        case .malformedResponse(let detail):
            return "响应解析失败：\(detail)"
        case .multipartIncomplete(let expected, let received):
            return "分片不完整：应为 \(expected)，实际 \(received)"
        case .checksumMismatch(let expected, let actual):
            return "校验和不一致：期望 \(expected)，实际 \(actual)"
        case .cancelled:
            return "已取消"
        case .io(let detail):
            return "本地读写失败：\(detail)"
        case .unknown(let detail):
            return detail
        }
    }

    /// Whether retrying the same operation could plausibly succeed.
    public var isRetryable: Bool {
        switch self {
        case .http(let status, _, _):
            if status == 408 || status == 429 { return true }
            return status >= 500 && status != 501
        case .io:
            return true
        case .malformedResponse:
            return false
        case .unknown:
            return true
        default:
            return false
        }
    }

    public var isAuthFailure: Bool {
        if case .http(let status, _, _) = self {
            return status == 401 || status == 403
        }
        return false
    }
}
