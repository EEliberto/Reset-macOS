import CommonCrypto
import Darwin
import Foundation
import LocalAuthentication
import Security
import SQLite3

/// Reads Grok Build / Cursor (`state.vscdb`) and Grok Bot (`sand-secrets.json`) local auth,
/// decrypting Chromium Safe Storage credentials and querying unified weekly, split, and Sand quotas.
struct GrokQuotaClient: Sendable {
    struct LocalAuthCandidate: Equatable, Sendable {
        enum Source: Equatable, Sendable {
            case grokBuild
            case grokBot
        }

        let source: Source
        let rawAccessToken: String
        let membershipType: String?
    }

    private let buildStorage: GrokSafeStorage
    private let botStorage: GrokSafeStorage
    private let readCandidates: @Sendable () -> [LocalAuthCandidate]
    private let load: @Sendable (URLRequest) async throws -> (Data, URLResponse)

    init(
        buildStorage: GrokSafeStorage = .build,
        botStorage: GrokSafeStorage = .bot,
        readCandidates: @escaping @Sendable () -> [LocalAuthCandidate] = { Self.discoverLocalAuthCandidates() },
        load: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse) = {
            try await URLSession.shared.data(for: $0)
        }
    ) {
        self.buildStorage = buildStorage
        self.botStorage = botStorage
        self.readCandidates = readCandidates
        self.load = load
    }

    func fetch(manual: Bool = false, now: Date = Date()) async throws -> ProviderUsage {
        let candidates = readCandidates()
        guard !candidates.isEmpty else {
            throw UsageReadError.notLoggedIn("Grok 未登录或未找到本地登录信息")
        }

        var lastError: Error?
        var triedAnyToken = false

        for candidate in candidates {
            try Task.checkCancellation()
            let token: String
            do {
                token = try resolveAccessToken(for: candidate, manual: manual)
            } catch {
                lastError = Self.moreActionableError(lastError, candidate: error)
                continue
            }

            triedAnyToken = true
            do {
                return try await fetchUsage(
                    token: token,
                    membershipType: candidate.membershipType,
                    now: now
                )
            } catch let error as UsageReadError {
                if case .unauthorized = error {
                    lastError = error
                    continue
                }
                throw error
            }
        }

        throw lastError ?? (triedAnyToken
            ? UsageReadError.unauthorized("Grok 登录已失效或没有额度接口权限")
            : UsageReadError.notLoggedIn("Grok 未登录或本地没有 access token"))
    }

    private func fetchUsage(token: String, membershipType: String?, now: Date) async throws -> ProviderUsage {
        let planInfoData: Data?
        do {
            planInfoData = try await postConnect(
                endpoint: "GetPlanInfo",
                body: Data("{}".utf8),
                token: token
            )
        } catch let error as UsageReadError {
            if case .unauthorized = error { throw error }
            planInfoData = nil
        } catch {
            try Task.checkCancellation()
            planInfoData = nil
        }

        let isMerged = Self.isMergedPlan(planInfoData)
        let periodBody = Data((isMerged ? #"{"personalScope":true}"# : "{}").utf8)

        async let periodResult: Result<Data, Error> = captureConnect(
            endpoint: "GetCurrentPeriodUsage",
            body: periodBody,
            token: token
        )
        async let prepaidData: Data? = isMerged ? optionalConnect(
            endpoint: "GetUserPrepaidBilling",
            body: Data("{}".utf8),
            token: token
        ) : nil
        async let sandData: Data? = optionalConnect(
            endpoint: "GetSandUsageStatus",
            body: Data("{}".utf8),
            token: token
        )

        let periodOutcome = await periodResult
        let resolvedPrepaid = await prepaidData
        let resolvedSand = await sandData

        let periodData: Data?
        switch periodOutcome {
        case .success(let data):
            periodData = data
        case .failure(let error):
            if case UsageReadError.unauthorized = error { throw error }
            if resolvedSand == nil { throw error }
            periodData = nil
        }

        return try Self.parseUsage(
            planInfoData: planInfoData,
            periodData: periodData,
            prepaidData: resolvedPrepaid,
            sandData: resolvedSand,
            dbMembershipType: membershipType,
            now: now
        )
    }

    private func captureConnect(endpoint: String, body: Data, token: String) async -> Result<Data, Error> {
        do {
            return .success(try await postConnect(endpoint: endpoint, body: body, token: token))
        } catch {
            return .failure(error)
        }
    }

    private func optionalConnect(endpoint: String, body: Data, token: String) async -> Data? {
        try? await postConnect(endpoint: endpoint, body: body, token: token)
    }

    private func resolveAccessToken(for candidate: LocalAuthCandidate, manual: Bool) throws -> String {
        let trimmed = candidate.rawAccessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw UsageReadError.notLoggedIn("Grok 未登录或本地没有 access token")
        }

        if trimmed.hasPrefix("plaintext:v1:") {
            let plain = String(trimmed.dropFirst("plaintext:v1:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !plain.isEmpty else { throw UsageReadError.notLoggedIn("Grok 本地登录令牌为空") }
            return plain
        }

        let safePrefix = "cursor-safe-storage:v1:"
        if trimmed.hasPrefix("cursor-safe-storage:") {
            guard trimmed.hasPrefix(safePrefix) else {
                throw UsageReadError.invalidResponse("Grok 本地加密凭据格式异常")
            }
            return try decryptBase64V10(
                String(trimmed.dropFirst(safePrefix.count)),
                storage: candidate.source == .grokBot ? botStorage : buildStorage,
                manual: manual
            )
        }

        if candidate.source == .grokBot && !Self.looksLikeJWT(trimmed) {
            return try decryptBase64V10(trimmed, storage: botStorage, manual: manual)
        }

        return trimmed
    }

    private func decryptBase64V10(_ base64: String, storage: GrokSafeStorage, manual: Bool) throws -> String {
        guard base64.utf8.count <= 65_536,
              let payload = Data(base64Encoded: base64),
              payload.starts(with: Data("v10".utf8)),
              payload.count > 3,
              (payload.count - 3).isMultiple(of: 16) else {
            throw UsageReadError.invalidResponse("Grok 本地加密凭据格式异常")
        }
        let ciphertext = Data(payload.dropFirst(3))
        switch storage.decrypt(ciphertext, allowInteraction: manual) {
        case .plaintext(let value):
            let token = Self.unwrapJSONStringIfNeeded(value).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else {
                throw UsageReadError.notLoggedIn("Grok 本地登录令牌为空")
            }
            return token
        case .authorizationRequired:
            throw UsageReadError.unavailable("需要访问钥匙串中的 \(storage.serviceName)，请手动刷新并允许")
        case .missing:
            throw UsageReadError.notLoggedIn("未找到 Grok 本地加密密钥，请在 Grok 中重新登录")
        case .unavailable:
            throw UsageReadError.unavailable("无法解密 Grok 本地登录令牌")
        }
    }

    private static func moreActionableError(_ current: Error?, candidate: Error) -> Error {
        guard let current else { return candidate }
        if case UsageReadError.unauthorized = current { return current }
        if case UsageReadError.unauthorized = candidate { return candidate }
        if case UsageReadError.unavailable = current { return current }
        if case UsageReadError.unavailable = candidate { return candidate }
        return current
    }

    private func postConnect(endpoint: String, body: Data, token: String) async throws -> Data {
        var request = URLRequest(url: URL(string: "https://api2.cursor.sh/aiserver.v1.DashboardService/\(endpoint)")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 12
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpBody = body
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("3.36.4", forHTTPHeaderField: "x-cursor-client-version")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")

        let (data, response) = try await load(request)
        guard let http = response as? HTTPURLResponse else {
            throw UsageReadError.unavailable("Grok 返回了无效网络响应")
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw UsageReadError.unauthorized("Grok 登录已失效或没有额度接口权限")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw UsageReadError.unavailable("Grok 额度接口 HTTP \(http.statusCode)")
        }
        return data
    }

    // MARK: - Local Auth Discovery

    static func candidateDatabaseURLs(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        [
            home.appendingPathComponent("Library/Application Support/Cursor/User/globalStorage/state.vscdb"),
            home.appendingPathComponent("Library/Application Support/Grok Build/User/globalStorage/state.vscdb")
        ]
    }

    static func botSecretsFileURL(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent("Library/Application Support/Grok Bot/sand-secrets.json")
    }

    static func discoverLocalAuthCandidates(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [LocalAuthCandidate] {
        var results: [LocalAuthCandidate] = []
        if let build = readBuildAuthCandidate(home: home) {
            results.append(build)
        }
        if let bot = readBotAuthCandidate(at: botSecretsFileURL(home: home)) {
            results.append(bot)
        }
        return results
    }

    static func readBuildAuthCandidate(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> LocalAuthCandidate? {
        let candidates = candidateDatabaseURLs(home: home).filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !candidates.isEmpty else { return nil }
        let ordered = candidates.sorted { lhs, rhs in
            let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return lDate > rDate
        }
        for dbURL in ordered {
            guard let values = try? readItemTableValues(
                at: dbURL,
                keys: ["cursorAuth/accessToken", "cursorAuth/stripeMembershipType"]
            ),
                  let rawToken = values["cursorAuth/accessToken"],
                  !rawToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                continue
            }
            return LocalAuthCandidate(
                source: .grokBuild,
                rawAccessToken: rawToken,
                membershipType: values["cursorAuth/stripeMembershipType"]
            )
        }
        return nil
    }

    static func readBotAuthCandidate(at url: URL) -> LocalAuthCandidate? {
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        if let accountsValue = root["cursor-accounts"] as? String,
           let accountsData = accountsValue.data(using: .utf8),
           let accountsRoot = try? JSONSerialization.jsonObject(with: accountsData) as? [String: Any],
           let active = accountsRoot["active"] as? String, !active.isEmpty,
           let accounts = accountsRoot["accounts"] as? [String: Any],
           let account = accounts[active] as? [String: Any],
           let rawToken = nonEmpty(account["cursor-access-token"] as? String) {
            return LocalAuthCandidate(source: .grokBot, rawAccessToken: rawToken, membershipType: nil)
        }

        if let rawToken = nonEmpty(root["cursor-access-token"] as? String) {
            return LocalAuthCandidate(source: .grokBot, rawAccessToken: rawToken, membershipType: nil)
        }

        return nil
    }

    static func readItemTableValues(at databaseURL: URL, keys: [String]) throws -> [String: String] {
        do {
            return try queryItemTable(at: databaseURL, keys: keys, immutable: false)
        } catch let failure as SQLiteFailure where failure.code == SQLITE_CANTOPEN && walSidecarsMissing(at: databaseURL) {
            return try queryItemTable(at: databaseURL, keys: keys, immutable: true)
        }
    }

    private static func queryItemTable(at databaseURL: URL, keys: [String], immutable: Bool) throws -> [String: String] {
        guard !keys.isEmpty else { return [:] }
        var db: OpaquePointer?
        let target = immutable ? "\(databaseURL.absoluteURL.absoluteString)?immutable=1" : databaseURL.path
        let flags = immutable ? (SQLITE_OPEN_READONLY | SQLITE_OPEN_URI) : SQLITE_OPEN_READONLY
        let openResult = sqlite3_open_v2(target, &db, flags, nil)
        guard openResult == SQLITE_OK else {
            let code = db.map(sqlite3_errcode) ?? openResult
            sqlite3_close(db)
            throw SQLiteFailure(code: code)
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 250)

        let placeholders = Array(repeating: "?", count: keys.count).joined(separator: ", ")
        let sql = "SELECT key, value FROM ItemTable WHERE key IN (\(placeholders));"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw SQLiteFailure(code: sqlite3_errcode(db))
        }
        defer { sqlite3_finalize(statement) }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, key) in keys.enumerated() {
            sqlite3_bind_text(statement, Int32(index + 1), key, -1, transient)
        }

        var results: [String: String] = [:]
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else {
                throw SQLiteFailure(code: sqlite3_errcode(db))
            }
            guard let keyPointer = sqlite3_column_text(statement, 0) else { continue }
            let key = String(cString: keyPointer)
            if let value = decodeSQLiteColumn(statement: statement, index: 1) {
                results[key] = unwrapJSONStringIfNeeded(value)
            }
        }
        return results
    }

    private static func decodeSQLiteColumn(statement: OpaquePointer?, index: Int32) -> String? {
        switch sqlite3_column_type(statement, index) {
        case SQLITE_TEXT:
            guard let pointer = sqlite3_column_text(statement, index) else { return nil }
            return String(cString: pointer)
        case SQLITE_BLOB:
            guard let bytes = sqlite3_column_blob(statement, index) else { return nil }
            let count = Int(sqlite3_column_bytes(statement, index))
            guard count > 0, count <= 131_072 else { return nil }
            let data = Data(bytes: bytes, count: count)
            if data.count.isMultiple(of: 2),
               stride(from: 0, to: data.count, by: 2).allSatisfy({
                   (1..<128).contains(data[$0]) && data[$0 + 1] == 0
               }),
               let utf16 = String(data: data, encoding: .utf16LittleEndian) {
                return utf16
            }
            return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16LittleEndian)
        default:
            return nil
        }
    }

    private static func walSidecarsMissing(at databaseURL: URL) -> Bool {
        !FileManager.default.fileExists(atPath: databaseURL.path + "-wal")
            && !FileManager.default.fileExists(atPath: databaseURL.path + "-shm")
    }

    static func unwrapJSONStringIfNeeded(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("\""),
              let data = trimmed.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(String.self, from: data) else {
            return trimmed
        }
        return decoded
    }

    private static func looksLikeJWT(_ value: String) -> Bool {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 3 && parts.allSatisfy { !$0.isEmpty } && value.count > 40
    }

    private struct SQLiteFailure: Error {
        let code: Int32
    }

    // MARK: - Response Parsing

    static func isMergedPlan(_ data: Data?) -> Bool {
        guard let data,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return false
        }
        return (root["isMerged"] as? Bool) == true
    }

    static func parseUsage(
        planInfoData: Data?,
        periodData: Data?,
        prepaidData: Data? = nil,
        sandData: Data? = nil,
        dbMembershipType: String? = nil,
        now: Date = Date()
    ) throws -> ProviderUsage {
        let planInfoRoot = planInfoData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let planInfo = planInfoRoot?["planInfo"] as? [String: Any]
        let isMerged = (planInfoRoot?["isMerged"] as? Bool) == true
        let isWeeklyPeriod = isWeeklyPlanPeriod(planInfo?["includedUsagePeriod"])

        let root = periodData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let planUsage = root?["planUsage"] as? [String: Any]
        let sand = parseSandUsage(sandData, now: now)

        if periodData != nil && root == nil {
            throw UsageReadError.invalidResponse("Grok 额度响应格式异常")
        }

        let planInfoReset = parseTimestamp(planInfo?["includedUsageResetsAt"])
        let planInfoCycleEnd = parseTimestamp(planInfo?["billingCycleEnd"])
        let periodCycleEnd = parseTimestamp(root?["billingCycleEnd"])
        let reset = (isMerged && isWeeklyPeriod)
            ? (planInfoReset ?? periodCycleEnd ?? planInfoCycleEnd ?? sand?.resetsAt)
            : (periodCycleEnd ?? planInfoReset ?? planInfoCycleEnd)
        let seconds = reset.map { max(1, Int($0.timeIntervalSince(now))) } ?? 30 * 86400

        let tier = [
            dbMembershipType,
            planInfo?["planName"] as? String,
            root?["planType"] as? String,
            root?["membershipType"] as? String,
            planUsage?["planType"] as? String,
            sand?.planLabel
        ].compactMap(nonEmpty).first

        let autoPercent = parsePercent(planUsage?["autoPercentUsed"])
        let apiPercent = parsePercent(planUsage?["apiPercentUsed"])
        let totalPercent = parsePercent(planUsage?["totalPercentUsed"])
        let monetaryPercent: Double? = {
            guard let used = parseDecimalDouble(planUsage?["includedSpend"]),
                  let limit = parseDecimalDouble(planUsage?["limit"]),
                  limit > 0 else { return nil }
            return clampPercent(used / limit * 100)
        }()

        let prepaid = parsePrepaidBilling(prepaidData, fallbackAvailableCents: sand?.prepaidAvailableCents)

        if isMerged && isWeeklyPeriod {
            let weeklyPercent = totalPercent
                ?? monetaryPercent
                ?? autoPercent
                ?? (sand?.isUnified == true ? sand?.usagePercent : nil)
            guard let weeklyPercent else {
                throw UsageReadError.invalidResponse("Grok 每周额度响应缺少使用比例")
            }
            return ProviderUsage(
                provider: .cursor,
                fiveHour: nil,
                sevenDay: QuotaWindow(utilization: weeklyPercent, resetsAt: reset, windowSeconds: 7 * 86400),
                monthly: nil,
                capturedAt: now,
                subscriptionTier: tier,
                api: prepaid.window,
                grokPrepaidUSD: prepaid.balanceUSD
            )
        }

        if let sand, sand.isUnified, let unifiedPercent = totalPercent ?? sand.usagePercent {
            return ProviderUsage(
                provider: .cursor,
                fiveHour: nil,
                sevenDay: QuotaWindow(
                    utilization: unifiedPercent,
                    resetsAt: sand.resetsAt ?? reset,
                    windowSeconds: 7 * 86400
                ),
                monthly: nil,
                capturedAt: now,
                subscriptionTier: tier,
                api: prepaid.window,
                grokPrepaidUSD: prepaid.balanceUSD
            )
        }

        let independentBotWindow = sand?.separateWindow()

        if tier?.lowercased() == "free", let freePercent = totalPercent ?? monetaryPercent {
            return ProviderUsage(
                provider: .cursor,
                fiveHour: nil,
                sevenDay: nil,
                monthly: QuotaWindow(utilization: freePercent, resetsAt: reset, windowSeconds: seconds),
                capturedAt: now,
                subscriptionTier: tier,
                grokPrepaidUSD: prepaid.balanceUSD,
                grokBot: independentBotWindow
            )
        }

        if autoPercent != nil || apiPercent != nil {
            return ProviderUsage(
                provider: .cursor,
                fiveHour: nil,
                sevenDay: nil,
                monthly: nil,
                capturedAt: now,
                subscriptionTier: tier,
                cursorAutoComposer: autoPercent.map { QuotaWindow(utilization: $0, resetsAt: reset, windowSeconds: seconds) },
                cursorAPI: apiPercent.map { QuotaWindow(utilization: $0, resetsAt: reset, windowSeconds: seconds) },
                grokPrepaidUSD: prepaid.balanceUSD,
                grokBot: independentBotWindow
            )
        }

        if let fallbackPercent = totalPercent ?? monetaryPercent {
            return ProviderUsage(
                provider: .cursor,
                fiveHour: nil,
                sevenDay: nil,
                monthly: QuotaWindow(utilization: fallbackPercent, resetsAt: reset, windowSeconds: seconds),
                capturedAt: now,
                subscriptionTier: tier,
                grokPrepaidUSD: prepaid.balanceUSD,
                grokBot: independentBotWindow
            )
        }

        if let sandWindow = sand?.fallbackWindow() {
            return ProviderUsage(
                provider: .cursor,
                fiveHour: nil,
                sevenDay: sand?.isTrial == true ? nil : sandWindow,
                monthly: sand?.isTrial == true ? sandWindow : nil,
                capturedAt: now,
                subscriptionTier: tier,
                grokPrepaidUSD: prepaid.balanceUSD
            )
        }

        throw UsageReadError.invalidResponse("Grok 额度响应缺少可用用量")
    }

    private struct SandUsageSummary {
        let usagePercent: Double?
        let resetsAt: Date?
        let isUnified: Bool
        let hasIncludedLimit: Bool
        let isTrial: Bool
        let planLabel: String?
        let prepaidAvailableCents: Int64?

        func separateWindow() -> QuotaWindow? {
            guard !isUnified, let usagePercent, hasIncludedLimit || isTrial else { return nil }
            return QuotaWindow(
                utilization: usagePercent,
                resetsAt: isTrial ? nil : resetsAt,
                windowSeconds: isTrial ? 30 * 86400 : 7 * 86400
            )
        }

        func fallbackWindow() -> QuotaWindow? {
            guard let usagePercent, isUnified || hasIncludedLimit || isTrial else { return nil }
            return QuotaWindow(
                utilization: usagePercent,
                resetsAt: isTrial ? nil : resetsAt,
                windowSeconds: isTrial ? 30 * 86400 : 7 * 86400
            )
        }
    }

    private static func parseSandUsage(_ data: Data?, now: Date) -> SandUsageSummary? {
        guard let data,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let usagePercent = parsePercent(root["usagePercent"])
        let resetsAt = parseTimestamp(root["nextResetTimestampUtc"])
        let isUnified = (root["isUnified"] as? Bool) == true
        let includedLimitZero = root["includedLimitZero"] as? Bool
        let hasNonZero = root["hasNonZeroIncludedLimit"] as? Bool
        let hasIncludedLimit = includedLimitZero.map { !$0 } ?? (hasNonZero == true)
        let trialExpiresAt = parseTimestamp(root["sandTrialExpiresAt"])
        let isTrial = !hasIncludedLimit && trialExpiresAt.map { $0 > now } == true
        let planLabel = nonEmpty(root["grokPlanLabel"] as? String)
            ?? nonEmpty(root["cursorPlanName"] as? String)
        let prepaidCents = parseInt64(root["prepaidAvailableCents"])
        return SandUsageSummary(
            usagePercent: usagePercent,
            resetsAt: resetsAt,
            isUnified: isUnified,
            hasIncludedLimit: hasIncludedLimit,
            isTrial: isTrial,
            planLabel: planLabel,
            prepaidAvailableCents: prepaidCents
        )
    }

    private static func isWeeklyPlanPeriod(_ raw: Any?) -> Bool {
        if let string = raw as? String {
            let normalized = string.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            return normalized == "INCLUDED_USAGE_PERIOD_WEEKLY" || normalized == "WEEKLY" || normalized == "2"
        }
        if let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            return number.intValue == 2
        }
        return false
    }

    private static func parsePrepaidBilling(
        _ data: Data?,
        fallbackAvailableCents: Int64?
    ) -> (balanceUSD: Double?, window: QuotaWindow?) {
        if let data,
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           (root["eligible"] as? Bool) == true,
           (root["billingMode"] as? String) == "PREPAID_BILLING_MODE_PREPAID",
           let available = parseInt64(root["availableCents"]), available > 0 {
            let balanceUSD = Double(available) / 100.0
            guard let funded = parseInt64(root["fundedCents"]), funded > 0, funded >= available else {
                return (balanceUSD, nil)
            }
            let spent = funded - available
            let utilization = clampPercent(Double(spent) / Double(funded) * 100)
            return (balanceUSD, QuotaWindow(utilization: utilization, resetsAt: nil, windowSeconds: 30 * 86400))
        }
        if let fallbackAvailableCents, fallbackAvailableCents > 0 {
            return (Double(fallbackAvailableCents) / 100.0, nil)
        }
        return (nil, nil)
    }

    private static func parsePercent(_ value: Any?) -> Double? {
        guard let number = parseDecimalDouble(value) else { return nil }
        return clampPercent(number)
    }

    private static func clampPercent(_ value: Double) -> Double {
        max(0, min(100, value))
    }

    private static func parseDecimalDouble(_ value: Any?) -> Double? {
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            let double = number.doubleValue
            return (double.isFinite && double >= 0) ? double : nil
        }
        if let string = value as? String,
           let double = Double(string.trimmingCharacters(in: .whitespacesAndNewlines)),
           double.isFinite, double >= 0 {
            return double
        }
        return nil
    }

    private static func parseInt64(_ value: Any?) -> Int64? {
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            let val = number.int64Value
            return val >= 0 ? val : nil
        }
        if let string = value as? String {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, let val = Int64(trimmed), val >= 0 {
                return val
            }
        }
        return nil
    }

    private static func parseTimestamp(_ value: Any?) -> Date? {
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            let raw = number.doubleValue
            guard raw.isFinite, raw > 0 else { return nil }
            return Date(timeIntervalSince1970: raw > 10_000_000_000 ? raw / 1000 : raw)
        }
        if let string = value as? String {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = fractional.date(from: trimmed) { return date }
            let plain = ISO8601DateFormatter()
            plain.formatOptions = [.withInternetDateTime]
            if let date = plain.date(from: trimmed) { return date }
            if let raw = Double(trimmed), raw.isFinite, raw > 0 {
                return Date(timeIntervalSince1970: raw > 10_000_000_000 ? raw / 1000 : raw)
            }
        }
        return nil
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

/// Decrypts Chromium / Electron Safe Storage tokens on macOS without triggering
/// Keychain UI prompts during background refreshes.
final class GrokSafeStorage: @unchecked Sendable {
    static let build = GrokSafeStorage(service: "Cursor Safe Storage", accounts: ["Cursor Key", "Cursor"])
    static let bot = GrokSafeStorage(service: "Grok Bot Safe Storage", accounts: ["Grok Bot Key", "Grok Bot"])

    enum SecretResult: Equatable, Sendable {
        case found(Data)
        case missing
        case authorizationRequired
        case unavailable
    }

    enum DecryptionResult: Equatable, Sendable {
        case plaintext(String)
        case authorizationRequired
        case missing
        case unavailable
    }

    let serviceName: String
    private let accounts: [String]
    private let lock = NSLock()
    private var cachedKey: Data?
    private let readSecret: @Sendable (String, Bool) -> SecretResult

    init(
        service: String,
        accounts: [String],
        readSecret: (@Sendable (String, Bool) -> SecretResult)? = nil
    ) {
        self.serviceName = service
        self.accounts = accounts
        self.readSecret = readSecret ?? { account, allowInteraction in
            Self.readKeychainSecret(service: service, account: account, allowInteraction: allowInteraction)
        }
    }

    func decrypt(_ ciphertext: Data, allowInteraction: Bool) -> DecryptionResult {
        lock.lock()
        defer { lock.unlock() }

        if let cachedKey, let plaintext = Self.decryptAES128CBC(ciphertext, key: cachedKey) {
            return .plaintext(plaintext)
        }
        cachedKey = nil

        var sawMissing = false
        for account in accounts {
            var result = readSecret(account, false)
            if result == .missing {
                sawMissing = true
                continue
            }
            if result == .authorizationRequired && allowInteraction {
                result = readSecret(account, true)
            }
            switch result {
            case .found(let password):
                guard let key = Self.deriveKey(from: password),
                      let plaintext = Self.decryptAES128CBC(ciphertext, key: key) else {
                    return .unavailable
                }
                cachedKey = key
                return .plaintext(plaintext)
            case .authorizationRequired:
                return .authorizationRequired
            case .missing:
                sawMissing = true
            case .unavailable:
                return .unavailable
            }
        }
        return sawMissing ? .missing : .unavailable
    }

    private static let legacyUIFailPolicy: String? = {
        guard let library = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_NOW) else {
            return nil
        }
        defer { dlclose(library) }
        guard let symbol = dlsym(library, "kSecUseAuthenticationUIFail"),
              let value = symbol.assumingMemoryBound(to: CFString?.self).pointee else {
            return nil
        }
        return value as String
    }()

    static func keychainQuery(
        service: String,
        account: String,
        allowInteraction: Bool,
        uiFailPolicy: String? = GrokSafeStorage.legacyUIFailPolicy
    ) -> [String: Any]? {
        guard allowInteraction || uiFailPolicy != nil else { return nil }
        let context = LAContext()
        context.interactionNotAllowed = !allowInteraction
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true,
            kSecUseAuthenticationContext as String: context
        ]
        // Legacy Chromium Keychain ACLs require the explicit UI-fail policy to stay silent.
        if !allowInteraction, let uiFailPolicy {
            query[kSecUseAuthenticationUI as String] = uiFailPolicy
        }
        return query
    }

    private static func readKeychainSecret(service: String, account: String, allowInteraction: Bool) -> SecretResult {
        guard let query = keychainQuery(service: service, account: account, allowInteraction: allowInteraction) else {
            return .unavailable
        }
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data, !data.isEmpty else { return .unavailable }
            return .found(data)
        case errSecItemNotFound:
            return .missing
        case errSecInteractionNotAllowed, errSecAuthFailed, errSecUserCanceled:
            return .authorizationRequired
        default:
            return .unavailable
        }
    }

    static func deriveKey(from password: Data) -> Data? {
        guard !password.isEmpty else { return nil }
        let salt = Array("saltysalt".utf8)
        var key = Data(count: kCCKeySizeAES128)
        let status = key.withUnsafeMutableBytes { output in
            password.withUnsafeBytes { input in
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    input.bindMemory(to: Int8.self).baseAddress,
                    password.count,
                    salt,
                    salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1),
                    1003,
                    output.bindMemory(to: UInt8.self).baseAddress,
                    kCCKeySizeAES128
                )
            }
        }
        return status == kCCSuccess ? key : nil
    }

    static func decryptAES128CBC(_ ciphertext: Data, key: Data) -> String? {
        let iv = [UInt8](repeating: 0x20, count: kCCBlockSizeAES128)
        let capacity = ciphertext.count + kCCBlockSizeAES128
        var output = Data(count: capacity)
        var written = 0
        let status = output.withUnsafeMutableBytes { destination in
            key.withUnsafeBytes { keyBytes in
                ciphertext.withUnsafeBytes { source in
                    CCCrypt(
                        CCOperation(kCCDecrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionPKCS7Padding),
                        keyBytes.baseAddress,
                        key.count,
                        iv,
                        source.baseAddress,
                        ciphertext.count,
                        destination.baseAddress,
                        capacity,
                        &written
                    )
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        return String(data: output.prefix(written), encoding: .utf8)
    }
}
