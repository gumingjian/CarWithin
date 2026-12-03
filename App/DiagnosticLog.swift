import Foundation

/// 详细日志开关。
///
/// 默认关闭。打开后协议层会记录每条触摸事件、每个未命名命令的 payload 摘要、
/// 帧发送细节等，便于用户自己导出日志反馈问题，无需单独提供诊断版安装包。
///
/// 用 UserDefaults 直读而不缓存，保证用户在设置里切换后立即生效。
enum DiagnosticLog {
    static let defaultsKey = "verboseLogging"

    static var verbose: Bool {
        UserDefaults.standard.bool(forKey: defaultsKey)
    }

    /// 十六进制摘要，超过 48 字节只保留前后各 24 字节。
    static func hex(_ data: Data, limit: Int = 48) -> String {
        guard !data.isEmpty else { return "-" }
        if data.count <= limit {
            return data.map { String(format: "%02x", $0) }.joined()
        }
        let head = data.prefix(limit / 2).map { String(format: "%02x", $0) }.joined()
        let tail = data.suffix(limit / 2).map { String(format: "%02x", $0) }.joined()
        return "\(head)…\(tail)(\(data.count)B)"
    }

    /// 尝试把 payload 当 UTF-8 文本返回（用于识别 JSON 类命令）。
    static func text(_ data: Data, limit: Int = 160) -> String? {
        guard let string = String(data: data, encoding: .utf8) else { return nil }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.allSatisfy({ $0.isASCII || $0.isLetter || $0.isNumber || $0.isWhitespace || "{}[]\":,._-/".contains($0) }) else {
            return nil
        }
        return trimmed.count > limit ? String(trimmed.prefix(limit)) + "…" : trimmed
    }
}
