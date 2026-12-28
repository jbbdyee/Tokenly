import Foundation

protocol UsageProvider {
    var name: String { get }
    func fetch() async throws -> UsageSnapshot
}

enum UsageProviderError: Error, Equatable {
    case cliUnavailable
    case connection
    case timeout
    case requestFailed(CodexRequestError)
    case invalidResponse

    var userMessage: String {
        switch self {
        case .cliUnavailable: return "Codex CLI를 찾거나 실행할 수 없습니다. 설치 상태를 확인해 주세요."
        case .connection: return "Codex app-server에 연결하지 못했습니다. 실행 환경을 확인해 주세요."
        case .timeout: return "Codex 사용량 조회 시간이 초과됐습니다. 잠시 후 다시 시도해 주세요."
        case .requestFailed(let error): return error.userMessage
        case .invalidResponse: return "Codex 사용량 응답을 해석하지 못했습니다."
        }
    }
}

/// Codex answered the usage request with an error. Its reason is shown in the popover so a person can act
/// on it, and is never logged. Reasons are cut to one short line with e-mail addresses and long
/// token-like runs masked.
struct CodexRequestError: Equatable {
    static let reasonLimit = 120

    let code: Int?
    let reason: String?
    /// Codex says its sign-in is gone (HTTP 401, `token_revoked`, an invalidated OAuth token). Judged on the
    /// whole message before it is cut, because the marker often sits past the first 120 characters.
    let needsLogin: Bool
    /// Codex got no answer from its server (offline, DNS, refused connection), so nothing was rejected.
    let isUnreachable: Bool
    /// The codex executable Tokenly ran, with the home folder shown as `~`.
    var cliPath: String?

    init(code: Int? = nil, reason: String? = nil, cliPath: String? = nil) {
        self.code = code
        self.reason = reason.flatMap(Self.sanitize)
        self.needsLogin = code == 401 || reason.map(Self.mentionsExpiredLogin) == true
        self.isUnreachable = reason?.lowercased().contains("error sending request") == true
        self.cliPath = cliPath
    }

    /// Reads a JSON-RPC `error` object (`{"code":…, "message":…}`); anything else keeps only "failed".
    init(rpcError: Any?) {
        let object = rpcError as? [String: Any]
        self.init(code: (object?["code"] as? NSNumber)?.intValue, reason: object?["message"] as? String)
    }

    /// An older CLI that does not know `account/rateLimits/read` (JSON-RPC "method not found").
    var isUnsupported: Bool {
        if code == -32601 { return true }
        guard let reason = reason?.lowercased() else { return false }
        return reason.contains("method not found") || reason.contains("unknown variant")
    }

    var userMessage: String {
        var text: String
        if needsLogin {
            text = "Codex 로그인이 만료됐습니다 · 터미널에서 codex login"
        } else if isUnreachable {
            // The raw reason and the executable path do not help here, so both are left out.
            return "Codex 서버에 연결하지 못했습니다. 인터넷 연결을 확인해 주세요."
        } else if isUnsupported {
            text = "Codex CLI가 사용량 요청을 지원하지 않습니다. Codex CLI를 업데이트해 주세요."
        } else if let reason {
            text = "Codex가 사용량 요청을 거절했습니다: \(reason)"
        } else {
            text = "Codex 사용량 요청에 실패했습니다. 로그인 상태와 실행 환경을 확인해 주세요."
        }
        if let cliPath { text += "\n사용한 codex: \(cliPath)" }
        return text
    }

    static func displayPath(_ path: String, home: String = NSHomeDirectory()) -> String {
        guard !home.isEmpty, path.hasPrefix(home + "/") else { return path }
        return "~" + path.dropFirst(home.count)
    }

    static func mentionsExpiredLogin(_ raw: String) -> Bool {
        let text = raw.lowercased()
        return text.contains("token_revoked") || text.contains("invalidated oauth token")
            || text.range(of: #"(?<![0-9])401(?![0-9])"#, options: .regularExpression) != nil
    }

    static func sanitize(_ raw: String) -> String? {
        let firstLine = raw.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        var text = firstLine.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        for (pattern, mask) in [(#"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#, "(이메일)"),
                                (#"[A-Za-z0-9_\-]{32,}"#, "(가림)")] {
            text = text.replacingOccurrences(of: pattern, with: mask, options: .regularExpression)
        }
        guard !text.isEmpty else { return nil }
        return text.count > reasonLimit ? String(text.prefix(reasonLimit)) + "…" : text
    }
}
