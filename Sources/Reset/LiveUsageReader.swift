import Foundation
import CryptoKit
import LocalAuthentication
import Security

enum UsageReadError: LocalizedError {
    case notLoggedIn(String)
    case subscriptionRequired(String)
    case unauthorized(String)
    case unavailable(String)
    case invalidResponse(String)

    var errorDescription: String? {
        switch self {
        case .subscriptionRequired(let message), .notLoggedIn(let message), .unauthorized(let message), .unavailable(let message), .invalidResponse(let message):
            message
        }
    }
}

struct LiveUsageReader: Sendable {
    private let gemini = AntigravityQuotaClient()
    private let claude = ClaudeQuotaReader()

    func read(for provider: ProviderKind, manual: Bool = false) async throws -> ProviderUsage {
        switch provider {
        case .chatGPT:
            return try await readChatGPT()
        case .claudeCode:
            let credential = try readClaudeCredential(manual: manual)
            return try await claude.fetch(credential.claudeAIOAuth)
        case .cursor:
            return try await readCursor()
        case .googleAntigravity:
            return try await gemini.fetch(manual: manual)
        }
    }

    private func readChatGPT() async throws -> ProviderUsage {
        let authURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/auth.json")
        guard let authData = try? Data(contentsOf: authURL) else {
            throw UsageReadError.notLoggedIn("未找到 ~/.codex/auth.json，请先登录 ChatGPT")
        }
        let auth: CodexAuth
        do {
            auth = try JSONDecoder().decode(CodexAuth.self, from: authData)
        } catch {
            throw UsageReadError.invalidResponse("ChatGPT 登录文件格式异常")
        }
        guard !auth.tokens.accessToken.isEmpty, !auth.tokens.accountID.isEmpty else {
            throw UsageReadError.notLoggedIn("ChatGPT 登录文件缺少 access_token 或 account_id")
        }

        var request = URLRequest(url: URL(string: "https://chatgpt.com/backend-api/wham/usage")!)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 12
        request.setValue("Bearer \(auth.tokens.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(auth.tokens.accountID, forHTTPHeaderField: "chatgpt-account-id")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue("no-cache", forHTTPHeaderField: "Pragma")
        request.setValue("Reset/0.1", forHTTPHeaderField: "User-Agent")
        let cache = ChatGPTQuotaCache(accountID: auth.tokens.accountID)
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            try validate(response, provider: .chatGPT)
            let usage = try parseChatGPT(data)
            try? cache.save(usage)
            return usage
        } catch UsageReadError.unauthorized(let message) {
            throw UsageReadError.unauthorized(message)
        } catch {
            try Task.checkCancellation()
            if let cached = cache.load() { return cached }
            throw error
        }
    }

    private func readCursor() async throws -> ProviderUsage {
        let databaseURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Cursor/User/globalStorage/state.vscdb")
        let query = "select value from ItemTable where key='cursorAuth/accessToken';"
        let token = try readSQLiteValue(databaseURL: databaseURL, query: query)
        guard !token.isEmpty else {
            throw UsageReadError.notLoggedIn("Cursor 未登录或本地没有 access token")
        }

        var request = URLRequest(url: URL(string: "https://api2.cursor.sh/aiserver.v1.DashboardService/GetCurrentPeriodUsage")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 12
        request.httpBody = Data("{}".utf8)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("3.10.20", forHTTPHeaderField: "x-cursor-client-version")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        let (data, response) = try await URLSession.shared.data(for: request)
        try validate(response, provider: .cursor)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let planUsage = root["planUsage"] as? [String: Any] else {
            throw UsageReadError.invalidResponse("Cursor 额度响应缺少 planUsage")
        }
        let reset = (root["billingCycleEnd"] as? NSNumber).flatMap { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
            ?? (root["billingCycleEnd"] as? String).flatMap { Double($0).map { Date(timeIntervalSince1970: $0 / 1000) } }
        let seconds = reset.map { max(1, Int($0.timeIntervalSinceNow)) } ?? 30 * 86400
        func meter(_ key: String) -> QuotaWindow? {
            guard let used = planUsage[key] as? NSNumber else { return nil }
            return QuotaWindow(utilization: used.doubleValue, resetsAt: reset, windowSeconds: seconds)
        }
        guard let autoComposer = meter("autoPercentUsed"),
              let cursorAPI = meter("apiPercentUsed") else {
            throw UsageReadError.invalidResponse("Cursor 额度响应缺少 Auto + Composer 或 API 用量")
        }
        let tier = (try? readSQLiteValue(
            databaseURL: databaseURL,
            query: "select value from ItemTable where key='cursorAuth/stripeMembershipType';"
        )) ?? (root["planType"] as? String)
            ?? (root["membershipType"] as? String)
            ?? (planUsage["planType"] as? String)
        return ProviderUsage(
            provider: .cursor,
            fiveHour: nil,
            sevenDay: nil,
            monthly: nil,
            capturedAt: Date(),
            subscriptionTier: tier,
            cursorAutoComposer: autoComposer,
            cursorAPI: cursorAPI
        )
    }

    private func readSQLiteValue(databaseURL: URL, query: String) throws -> String {
        let output = Pipe()
        let error = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = ["-readonly", databaseURL.path, query]
        process.standardOutput = output
        process.standardError = error
        do {
            try process.run()
        } catch {
            throw UsageReadError.notLoggedIn("无法读取 Cursor 本地登录状态")
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let value = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            throw UsageReadError.notLoggedIn("Cursor 未登录或本地状态数据库不可读")
        }
        return value
    }

    // Missing credentials or a 403 are not evidence that an account is on Free.
    // Only an explicit plan value can produce the subscription-required state.
    static func validateClaudeSubscription(_ subscriptionType: String?) throws {
        if subscriptionType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "free" {
            throw UsageReadError.subscriptionRequired("当前登录信息标记为免费方案。额度查询需受支持的订阅；如已升级，请重新登录 Claude Code。")
        }
    }

    private func readClaudeCredential(manual: Bool) throws -> ClaudeCredential {
        let context = LAContext()
        context.interactionNotAllowed = !manual
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecAttrService: "Claude Code-credentials",
            kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne, kSecUseAuthenticationContext: context
        ]
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        let credentialData: Data
        if status == errSecSuccess, let data = value as? Data {
            credentialData = data
        } else if status == errSecItemNotFound {
            let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/.credentials.json")
            guard let data = try? Data(contentsOf: file) else {
                throw UsageReadError.notLoggedIn("请先在 Claude Code 中登录")
            }
            credentialData = data
        } else {
            throw UsageReadError.unavailable("无法读取 Claude 登录信息，请手动刷新并允许访问钥匙串")
        }
        do {
            return try JSONDecoder().decode(ClaudeCredential.self, from: credentialData)
        } catch {
            throw UsageReadError.invalidResponse("Claude 登录凭据格式异常")
        }
    }

    private func validate(_ response: URLResponse, provider: ProviderKind) throws {
        guard let http = response as? HTTPURLResponse else {
            throw UsageReadError.unavailable("\(provider.title) 返回了无效网络响应")
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw UsageReadError.unauthorized("\(provider.title) 登录已失效或没有额度接口权限")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw UsageReadError.unavailable("\(provider.title) 额度接口 HTTP \(http.statusCode)")
        }
    }

    private func parseChatGPT(_ data: Data) throws -> ProviderUsage {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rateLimit = root["rate_limit"] as? [String: Any] else {
            throw UsageReadError.invalidResponse("ChatGPT 额度响应缺少 rate_limit")
        }
        let windows = ["primary_window", "secondary_window"].compactMap { rateLimit[$0] as? [String: Any] }
        var fiveHour: QuotaWindow?
        var sevenDay: QuotaWindow?
        var monthly: QuotaWindow?
        for window in windows {
            guard let parsed = parseWindow(window) else { continue }
            if parsed.windowSeconds <= 6 * 3600 {
                fiveHour = parsed
            } else if parsed.windowSeconds <= 10 * 86400 {
                sevenDay = parsed
            } else {
                monthly = parsed
            }
        }
        guard fiveHour != nil || sevenDay != nil || monthly != nil else {
            throw UsageReadError.invalidResponse("ChatGPT 额度窗口解析失败")
        }
        let api = Self.parseAPIWindow(in: root) ?? unavailableChatGPTCredits(in: root)
        return ProviderUsage(
            provider: .chatGPT,
            fiveHour: fiveHour,
            sevenDay: sevenDay,
            monthly: monthly,
            capturedAt: Date(),
            subscriptionTier: root["plan_type"] as? String,
            api: api
        )
    }

    static func parseClaude(_ data: Data) throws -> ProviderUsage {
        guard var root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw UsageReadError.invalidResponse("Claude 额度响应无效")
        }
        let five = parseClaudeWindow(root["five_hour"], seconds: 5 * 3600)
        let seven = parseClaudeWindow(root["seven_day"], seconds: 7 * 86400)
            ?? parseClaudeWindow(root["seven_day_oauth_apps"], seconds: 7 * 86400)
        guard five != nil || seven != nil else {
            throw UsageReadError.unavailable("Claude 未返回可用额度")
        }
        if let extra = root["extra_usage"] as? [String: Any], extra["is_enabled"] as? Bool == false {
            root.removeValue(forKey: "extra_usage")
        }
        let api = parseAPIWindow(in: root)
        return ProviderUsage(provider: .claudeCode, fiveHour: five, sevenDay: seven, monthly: nil, capturedAt: Date(), api: api)
    }

    private static func parseFlexibleDate(_ value: String?) -> Date? {
        guard let value, !value.isEmpty else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: value) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let date = plain.date(from: value) { return date }
        if let seconds = Double(value) {
            return Date(timeIntervalSince1970: seconds > 10_000_000_000 ? seconds / 1000 : seconds)
        }
        return nil
    }

    private func parseWindow(_ value: [String: Any]) -> QuotaWindow? {
        guard let utilization = value["used_percent"] as? NSNumber,
              let seconds = value["limit_window_seconds"] as? NSNumber else { return nil }
        let reset = (value["reset_at"] as? NSNumber).flatMap { Date(timeIntervalSince1970: $0.doubleValue) }
            ?? Self.parseFlexibleDate(value["reset_at"] as? String)
            ?? Self.parseFlexibleDate(value["resets_at"] as? String)
        return QuotaWindow(utilization: utilization.doubleValue, resetsAt: reset, windowSeconds: seconds.intValue)
    }

    private static func parseClaudeWindow(_ value: Any?, seconds: Int) -> QuotaWindow? {
        guard let node = value as? [String: Any],
              let utilization = node["utilization"] as? NSNumber,
              CFGetTypeID(utilization) != CFBooleanGetTypeID(),
              utilization.doubleValue >= 0 else { return nil }
        let reset = ["resets_at", "reset_at"].lazy.compactMap { key in
            parseFlexibleDate(node[key] as? String ?? (node[key] as? NSNumber)?.stringValue)
        }.first
        return QuotaWindow(utilization: utilization.doubleValue, resetsAt: reset, windowSeconds: seconds)
    }

    private static func parseAPIWindow(in root: [String: Any]) -> QuotaWindow? {
        let keys = ["extra_usage", "api_usage", "credits", "spend_control"]
        for key in keys {
            guard let node = root[key] as? [String: Any] else { continue }
            let utilization = (node["utilization"] as? NSNumber)?.doubleValue
                ?? (node["used_percent"] as? NSNumber)?.doubleValue
                ?? (node["percent_used"] as? NSNumber)?.doubleValue
                ?? ratio(node, used: "used", limit: "limit")
                ?? ratio(node, used: "current_usage", limit: "monthly_limit")
                ?? ratio(node, used: "used_credits", limit: "monthly_limit")
                ?? ratio(node, used: "used_amount", limit: "limit_amount")
            guard let utilization, utilization.isFinite else { continue }
            let reset = parseFlexibleDate(node["resets_at"] as? String)
                ?? (node["reset_at"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
                ?? parseFlexibleDate(node["reset_at"] as? String)
            return QuotaWindow(
                utilization: max(0, min(100, utilization)),
                resetsAt: reset,
                windowSeconds: 30 * 86400
            )
        }
        return nil
    }

    private static func ratio(_ node: [String: Any], used: String, limit: String) -> Double? {
        guard let used = node[used] as? NSNumber,
              let limit = node[limit] as? NSNumber,
              limit.doubleValue > 0 else { return nil }
        return used.doubleValue / limit.doubleValue * 100
    }

    private func unavailableChatGPTCredits(in root: [String: Any]) -> QuotaWindow? {
        guard let credits = root["credits"] as? [String: Any],
              credits["has_credits"] as? Bool == false else { return nil }
        return QuotaWindow(utilization: 100, resetsAt: nil, windowSeconds: 30 * 86400)
    }
}

final class LocalAntigravitySession: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static let delegate = LocalAntigravitySession()
    static let shared: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }()

    // A local quota endpoint must never redirect the request or its CSRF token.
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.host == "127.0.0.1",
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
}

struct ChatGPTQuotaCache: Sendable {
    private let url: URL
    private let account: Data

    private struct Snapshot: Codable {
        let account: Data
        let usage: ProviderUsage
    }

    init(accountID: String, url: URL = URL.applicationSupportDirectory.appendingPathComponent("Reset!/chatgpt-quota.json")) {
        self.url = url
        account = Data(SHA256.hash(data: Data(accountID.utf8)))
    }

    func save(_ usage: ProviderUsage) throws {
        guard usage.provider == .chatGPT, usage.isCached != true else { return }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(Snapshot(account: account, usage: usage))
        try data.write(to: url, options: .atomic)
    }

    func load(now: Date = Date()) -> ProviderUsage? {
        guard let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data),
              snapshot.account == account, snapshot.usage.provider == .chatGPT else { return nil }
        return snapshot.usage.cachedSnapshot(now: now)
    }
}

private struct CodexAuth: Decodable {
    let tokens: Tokens
    struct Tokens: Decodable {
        let accessToken: String
        let accountID: String
        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case accountID = "account_id"
        }
    }
}

/// Only the last measurement lives in memory. Never reuse it across sign-ins.
actor ClaudeQuotaReader {
    private var identity: SHA256.Digest?
    private var latest: ProviderUsage?
    private var retryAt: Date?
    private var running = false

    func fetch(
        _ login: ClaudeCredential.OAuth, now: Date = Date(),
        load: @Sendable (URLRequest) async throws -> (Data, URLResponse) = {
            try await URLSession.shared.data(for: $0)
        }
    ) async throws -> ProviderUsage {
        try Task.checkCancellation()
        guard !running else { throw UsageReadError.unavailable("Claude 额度查询中") }
        running = true
        defer { running = false }
        let key = SHA256.hash(data: Data(login.accessToken.utf8))
        if identity != key {
            identity = key
            latest = nil
            retryAt = nil
        }
        try LiveUsageReader.validateClaudeSubscription(login.subscriptionType)
        guard !login.accessToken.isEmpty else { throw UsageReadError.notLoggedIn("请先在 Claude Code 中登录") }
        if let expires = login.expiresAt,
           (expires > 10_000_000_000 ? expires / 1000 : expires) <= now.timeIntervalSince1970 {
            latest = nil
            throw UsageReadError.unauthorized("请在 Claude Code 中重新登录")
        }
        if let scopes = login.scopes, !scopes.contains("user:profile") {
            throw UsageReadError.unavailable("当前登录没有额度查询权限，请在 Claude Code 中重新登录")
        }
        let limited = UsageReadError.unavailable("Claude 查询过于频繁，请稍后重试")
        if let retryAt, retryAt > now {
            if let cached = latest?.cachedSnapshot(now: now) { return cached }
            throw limited
        }
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!)
        request.timeoutInterval = 12
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Bearer \(login.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Reset/0.1", forHTTPHeaderField: "User-Agent")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await load(request)
        } catch {
            try Task.checkCancellation()
            if let cached = latest?.cachedSnapshot(now: now) { return cached }
            throw error
        }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw UsageReadError.invalidResponse("Claude 响应无效") }
        switch http.statusCode {
        case 200..<300:
            var usage = try LiveUsageReader.parseClaude(data)
            usage.capturedAt = now
            usage.subscriptionTier = login.subscriptionType
            latest = usage
            return usage
        case 401, 403:
            latest = nil
            if http.statusCode == 403 { throw UsageReadError.unavailable("当前账号没有 Claude 额度查询权限") }
            throw UsageReadError.unauthorized("请在 Claude Code 中重新登录")
        case 429, 500..<600:
            let throttled = http.statusCode == 429
            if throttled {
                let seconds = http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) ?? 300
                retryAt = now.addingTimeInterval(max(1, seconds))
            }
            if let cached = latest?.cachedSnapshot(now: now) { return cached }
            throw throttled ? limited : UsageReadError.unavailable("Claude 服务暂不可用")
        default:
            throw UsageReadError.unavailable("Claude 额度接口 HTTP \(http.statusCode)")
        }
    }
}

struct ClaudeCredential: Decodable, Sendable {
    let claudeAIOAuth: OAuth
    enum CodingKeys: String, CodingKey { case claudeAIOAuth = "claudeAiOauth" }
    struct OAuth: Decodable, Sendable {
        let accessToken: String
        let subscriptionType: String?
        var scopes: [String]? = nil
        var expiresAt: Double? = nil
    }
}
