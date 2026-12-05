import SwiftUI
import R2Core

/// Minimal design tokens. Everything else comes from the system so the app
/// matches iOS conventions instead of inventing its own visual language.
enum Theme {
    static let rowSpacing: CGFloat = 10
    static let iconWidth: CGFloat = 26
    static let progressHeight: CGFloat = 3
    static let compactSpacing: CGFloat = 4
}

extension TransferState {
    var displayName: String {
        switch self {
        case .queued: return "等待中"
        case .running: return "传输中"
        case .paused: return "已暂停"
        case .failed: return "失败"
        case .completed: return "已完成"
        case .cancelled: return "已取消"
        }
    }
}

extension TransferKind {
    var displayName: String { self == .upload ? "上传" : "下载" }

    var symbolName: String {
        self == .upload ? "arrow.up.circle.fill" : "arrow.down.circle.fill"
    }
}

extension TransferJob {
    var subtitle: String {
        let transferred = ByteFormatter.string(transferredBytes)
        let total = totalBytes > 0 ? ByteFormatter.string(totalBytes) : "—"
        return "\(transferred) / \(total)"
    }

    var statusColor: Color {
        switch state {
        case .completed: return .green
        case .failed: return .red
        case .paused: return .orange
        case .cancelled: return .secondary
        case .running, .queued: return .accentColor
        }
    }

    var showsProgress: Bool {
        !state.isTerminal && totalBytes > 0
    }
}

extension R2Error {
    var userMessage: String {
        errorDescription ?? "未知错误"
    }
}
