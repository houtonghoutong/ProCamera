import Foundation

// MARK: - URL builder

/// Builds the final chat/completions URL from whatever the user typed in settings.
/// Handles trailing slashes, and cases where the user already appended the full path.
enum URLBuilder {
    static func chatCompletionsURL(base: String) -> URL {
        var stripped = base.trimmingCharacters(in: .whitespacesAndNewlines)
        while stripped.hasSuffix("/") { stripped.removeLast() }
        if stripped.hasSuffix("/chat/completions") || stripped.hasSuffix("chat/completions") {
            return URL(string: stripped) ?? fallback
        }
        return URL(string: "\(stripped)/chat/completions") ?? fallback
    }

    private static let fallback = URL(string: "https://api.openai.com/v1/chat/completions")!

    /// Returns a non-nil warning string when the base URL will be rejected by iOS ATS.
    /// Call this before making any request so the UI can surface it immediately.
    static func atsWarning(for baseURL: String) -> String? {
        let lower = baseURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasPrefix("http://") {
            return "Base URL 以 http:// 开头，iOS ATS 安全策略会拒绝明文 HTTP 请求。请改用 https:// 地址。"
        }
        // Empty or not yet typed — no warning
        if lower.isEmpty || lower == "https://" { return nil }
        // If it doesn't start with https://, warn
        if !lower.hasPrefix("https://") {
            return "Base URL 格式不正确，请以 https:// 开头。"
        }
        return nil
    }
}

// MARK: - Shared HTTP status-code → Chinese suffix mapping
// Single source of truth used by both PlacementAPIError and APIConnectivityTest.

extension URLBuilder {
    /// Returns a parenthesised Chinese hint for well-known HTTP error codes, or "" otherwise.
    static func httpErrorSuffix(_ statusCode: Int) -> String {
        switch statusCode {
        case 401: return "（Key 无效）"
        case 403: return "（权限不足）"
        case 404: return "（模型名或地址错误）"
        case 429: return "（额度/限速/结算未生效）"
        case 500: return "（服务器内部错误）"
        case 503: return "（服务不可用）"
        default:  return ""
        }
    }
}

// MARK: - Shared TLS/network URLError → Chinese message mapping
// Used by both PlacementAPIClient and APIConnectivityTest.

extension URLBuilder {
    /// Converts a URLError into a user-readable Chinese string.
    /// TLS-specific codes get a detailed checklist; generic codes get a short message.
    static func networkErrorMessage(from urlError: URLError) -> String {
        switch urlError.code {

        // ── TLS / certificate errors ──────────────────────────────────────────────
        case .secureConnectionFailed:
            return "TLS 安全连接失败。请检查：\n" +
                   "① Base URL 是否以 https:// 开头\n" +
                   "② 该 API 地址的 SSL 证书是否有效（非自签名、未过期）\n" +
                   "③ 手机「设置→通用→日期与时间」是否已开启「自动设置」"

        case .serverCertificateUntrusted,
             .serverCertificateNotYetValid,
             .serverCertificateHasBadDate:
            return "服务器 SSL 证书不受信任或已过期。请检查：\n" +
                   "① 该 API 地址证书是否由受信任机构签发\n" +
                   "② 手机系统时间是否设置为自动（证书日期校验依赖本机时间）"

        case .clientCertificateRejected,
             .clientCertificateRequired:
            return "服务器要求客户端证书，当前不支持此认证方式。请换用不需要客户端证书的 API 地址。"

        case .serverCertificateHasUnknownRoot:
            return "服务器使用了自签名证书（根证书不受信任），iOS ATS 拒绝了此连接。请换用有效 CA 证书的 API 地址。"

        // ── Connectivity errors ───────────────────────────────────────────────────
        case .timedOut:
            return "网络请求超时。请检查网络信号，或确认 API 服务是否可访问。"

        case .notConnectedToInternet,
             .networkConnectionLost,
             .dataNotAllowed:
            return "网络不可用。如果 Base URL 是 http:// 开头，iOS 会直接拒绝——请改为 https://。"

        case .cannotFindHost,
             .cannotConnectToHost:
            return "无法连接到服务器（\(urlError.failingURL?.host ?? "未知域名")）。请检查 Base URL 是否正确。"

        case .dnsLookupFailed:
            return "DNS 解析失败，域名无法访问。请检查 Base URL 中的域名拼写。"

        default:
            return "网络错误（\(urlError.code.rawValue)）：\(urlError.localizedDescription)"
        }
    }
}
