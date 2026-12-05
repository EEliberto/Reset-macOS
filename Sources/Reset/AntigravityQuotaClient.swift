import AppKit
import Foundation

struct AntigravityQuotaClient {
    struct Connection: Sendable {
        let pid: Int32
        let port: Int
        let csrfToken: String
        var scheme: String = "https"
    }

    private let fileManager = FileManager.default

    func fetch() async throws -> ProviderUsage {
        do {
            let usage = try await fetchLiveQuota()
            try? cache(usage)
            return usage
        } catch {
            switch error {
            case UsageReadError.unauthorized, UsageReadError.notLoggedIn:
                try? fileManager.removeItem(at: cacheURL)
            default:
                if let cached = cachedUsage() { return cached }
            }
            throw error
        }
    }

    private func fetchLiveQuota() async throws -> ProviderUsage {
        do {
            return try await fetchDesktopQuota()
        } catch {
            guard let cli = await quotaCLI() else { throw error }
            return try await Self.fetchCLIQuota(at: cli)
        }
    }

    private func fetchDesktopQuota() async throws -> ProviderUsage {
        let connections = try await discoverConnections()
        var lastError: Error?
        for connection in connections {
            do {
                let summary = try await request(
                    connection: connection,
                    path: "exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary",
                    body: Data(#"{"forceRefresh":true}"#.utf8)
                )
                var usage = try Self.parseQuotaSummary(summary)
                if let status = try? await request(
                    connection: connection,
                    path: "exa.language_server_pb.LanguageServerService/GetUserStatus",
                    body: try JSONSerialization.data(withJSONObject: [
                        "metadata": [
                            "ideName": "antigravity",
                            "extensionName": "antigravity",
                            "ideVersion": "unknown",
                            "locale": "en",
                        ],
                    ])
                ) {
                    usage.aiCredits = Self.parseCredits(status)
                }
                return usage
            } catch {
                lastError = error
            }
        }
        throw lastError ?? UsageReadError.unavailable("Gemini 本机额度服务不可用")
    }

    private func quotaCLI() async -> String? {
        let installedApp = await MainActor.run {
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.GeminiMacOS")
        }
        let candidates = [
            "/Applications/Gemini.app/Contents/Helpers/agy",
            installedApp?.appendingPathComponent("Contents/Helpers/agy").path,
            fileManager.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/agy").path,
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy",
        ]
        return candidates.compactMap { $0 }.first(where: fileManager.isExecutableFile(atPath:))
    }

    private static func fetchCLIQuota(at path: String) async throws -> ProviderUsage {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result { try runQuotaCommand(at: path) })
            }
        }
    }

    private static func runQuotaCommand(at path: String) throws -> ProviderUsage {
        // Keep stderr separate so diagnostic output cannot invalidate successful JSON.
        guard let diagnostics = tmpfile() else { throw UsageReadError.unavailable("无法启动 Gemini 额度查询") }
        defer { fclose(diagnostics) }
        let errors = FileHandle(fileDescriptor: fileno(diagnostics), closeOnDealloc: false)
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/timeout")
        process.arguments = ["-k", "1", "16", path, "--output-format", "json", "--print-timeout", "12s", "--print", "/usage"]
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        try errors.seek(toOffset: 0)
        let diagnostic = String(decoding: try errors.read(upToCount: 65_536) ?? Data(), as: UTF8.self)
        return try parseCLIQuota(data, exitCode: process.terminationStatus, diagnostic: diagnostic)
    }

    static func parseCLIQuota(_ data: Data, exitCode: Int32, diagnostic: String) throws -> ProviderUsage {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let envelope = try? decoder.decode(CLIQuotaEnvelope.self, from: data)
        guard exitCode == 0, envelope?.status == "SUCCESS" else {
            let message = [envelope?.error, envelope?.response, diagnostic, envelope == nil ? String(decoding: data, as: UTF8.self) : nil]
                .compactMap { $0 }.joined(separator: " ").lowercased()
            if ["invalid_grant", "invalid_token", "token_expired", "token expired", "token is expired", "token has expired",
                "token has been expired", "token has been revoked", "refresh token is invalid"].contains(where: message.contains) {
                throw UsageReadError.unauthorized("Gemini 授权已失效，请在 agy 中重新登录")
            }
            if ["not logged in", "not signed in", "no credentials", "no cached credentials",
                "no stored credentials", "authentication required", "login required", "please log in", "please run agy login"].contains(where: message.contains) {
                throw UsageReadError.notLoggedIn("请先在终端运行 agy 并登录 Gemini")
            }
            if ["unauthenticated", "401 unauthorized", "http 401", "invalid authentication credentials"].contains(where: message.contains) {
                throw UsageReadError.unauthorized("Gemini 授权已失效，请在 agy 中重新登录")
            }
            throw UsageReadError.unavailable("暂时无法读取 Gemini 额度")
        }
        guard let command = envelope?.command, command.name == "usage", let groups = command.data?.groups else {
            throw UsageReadError.invalidResponse("Gemini CLI 没有返回额度")
        }
        return try usage(from: groups)
    }

    func discoverConnections() async throws -> [Connection] {
        guard let processList = command("/bin/ps", ["-ax", "-o", "pid=,command="]) else {
            throw UsageReadError.unavailable("无法枚举 Gemini 进程")
        }
        var results: [Connection] = []
        var hubError: Error?
        for line in processList.split(separator: "\n").map(String.init) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard let pid = fields.first.flatMap({ Int32($0) }) else { continue }
            if let port = Self.geminiHubPort(in: line), listeningPorts(pid: pid).contains(port) {
                do {
                    // New hubs publish their connection details in the per-user daemon directory.
                    let metadata = fileManager.homeDirectoryForCurrentUser
                        .appendingPathComponent(".gemini/antigravity/daemon/hub_\(port).json")
                    if let data = try? Data(contentsOf: metadata),
                       let token = Self.hubToken(in: data, pid: pid, port: port) {
                        results.append(Connection(pid: pid, port: port, csrfToken: token, scheme: "http"))
                        continue
                    }
                    var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/")!)
                    request.timeoutInterval = 4
                    let (data, response) = try await LocalAntigravitySession.shared.data(for: request)
                    guard (response as? HTTPURLResponse)?.statusCode == 200,
                          let token = Self.hubCSRFToken(in: data) else {
                        throw UsageReadError.unavailable("无法读取 Gemini 本机会话，请重新打开 Gemini")
                    }
                    results.append(Connection(pid: pid, port: port, csrfToken: token, scheme: "http"))
                } catch { hubError = error }
                continue
            }
            guard Self.isLegacyLanguageServer(line),
                  let token = Self.flagValue("--csrf_token", in: line),
                  !token.isEmpty else { continue }
            for port in listeningPorts(pid: pid) {
                results.append(Connection(pid: pid, port: port, csrfToken: token))
            }
        }
        results.sort {
            if $0.pid != $1.pid { return $0.pid < $1.pid }
            return $0.port < $1.port
        }
        if results.isEmpty, let hubError { throw hubError }
        return results
    }

    static func geminiHubPort(in command: String) -> Int? {
        let lower = command.lowercased()
        guard lower.contains("/gemini.app/contents/helpers/agy "),
              command.split(whereSeparator: \.isWhitespace).contains("--hub"),
              let rawPort = flagValue("--hub-port", in: command),
              let port = Int(rawPort), (1...65535).contains(port) else { return nil }
        return port
    }

    static func isLegacyLanguageServer(_ command: String) -> Bool {
        let lower = command.lowercased()
        return ["/antigravity.app/", "/antigravity ide.app/", "/gemini.app/"].contains(where: lower.contains)
            && (lower.contains("language_server") || lower.contains("language-server"))
    }

    static func hubToken(in data: Data, pid: Int32, port: Int) -> String? {
        struct Hub: Decodable {
            let pid: Int32
            let httpPort: Int
            let csrfToken: String
        }
        guard let hub = try? JSONDecoder().decode(Hub.self, from: data),
              hub.pid == pid, hub.httpPort == port, !hub.csrfToken.isEmpty else { return nil }
        return hub.csrfToken
    }

    static func hubCSRFToken(in data: Data) -> String? {
        guard let html = String(data: data, encoding: .utf8),
              let regex = try? NSRegularExpression(pattern: #"__APP_CONFIG__\s*=\s*(\{[^\n]*?\})\s*;"#),
              let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              let range = Range(match.range(at: 1), in: html),
              let config = try? JSONSerialization.jsonObject(with: Data(html[range].utf8)) as? [String: Any],
              let token = config["csrfToken"] as? String, !token.isEmpty else { return nil }
        return token
    }

    private func request(connection: Connection, path: String, body: Data) async throws -> Data {
        var request = URLRequest(url: URL(string: "\(connection.scheme)://127.0.0.1:\(connection.port)/\(path)")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 6
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        request.setValue(connection.csrfToken, forHTTPHeaderField: "X-Codeium-Csrf-Token")
        let (data, response) = try await LocalAntigravitySession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw UsageReadError.unavailable("Gemini 本机服务没有响应")
        }
        if http.statusCode == 429 {
            throw UsageReadError.unavailable("Gemini 请求过于频繁，请稍后重试")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw UsageReadError.unavailable("Gemini 本机接口 HTTP \(http.statusCode)")
        }
        return data
    }

    static func parseQuotaSummary(_ data: Data) throws -> ProviderUsage {
        let envelope = try JSONDecoder().decode(QuotaEnvelope.self, from: data)
        let rawGroups = envelope.response?.groups ?? envelope.summary?.groups ?? envelope.groups ?? []
        return try usage(from: rawGroups)
    }

    private static func usage(from rawGroups: [QuotaGroupDTO]) throws -> ProviderUsage {
        let groups = rawGroups.compactMap { raw -> QuotaGroup? in
            let enabled = raw.buckets.filter { $0.disabled != true }
            let five = enabled.first(where: { bucket in
                let key = bucket.searchKey
                return key.contains("5h") || key.contains("five") || key.contains("session")
            }).flatMap { quotaWindow($0, seconds: 5 * 3600) }
            let weekly = enabled.first(where: { $0.searchKey.contains("week") })
                .flatMap { quotaWindow($0, seconds: 7 * 86_400) }
            guard let name = raw.displayName ?? raw.name, five != nil || weekly != nil else { return nil }
            return QuotaGroup(name: name, fiveHour: five, sevenDay: weekly)
        }
        guard !groups.isEmpty else {
            throw UsageReadError.invalidResponse("Gemini 没有返回可识别的额度窗口")
        }
        return ProviderUsage(
            provider: .googleAntigravity,
            fiveHour: nil,
            sevenDay: nil,
            monthly: nil,
            capturedAt: Date(),
            groups: groups
        )
    }

    private static func quotaWindow(_ bucket: QuotaBucketDTO, seconds: Int) -> QuotaWindow? {
        guard let fraction = bucket.fraction else { return nil }
        return QuotaWindow(
            utilization: 100 - max(0, min(1, fraction)) * 100,
            resetsAt: flexibleDate(bucket.resetTime) ?? relativeDate(bucket.description),
            windowSeconds: seconds
        )
    }

    private static func parseCredits(_ data: Data) -> Double? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let status = root["userStatus"] as? [String: Any],
              let tier = status["userTier"] as? [String: Any],
              let credits = tier["availableCredits"] as? [[String: Any]] else { return nil }
        let total = credits.reduce(0.0) {
            $0 + (($1["creditAmount"] as? NSNumber)?.doubleValue
                ?? ($1["creditAmount"] as? String).flatMap(Double.init)
                ?? 0)
        }
        return total > 0 ? total : nil
    }

    private static func flagValue(_ flag: String, in command: String) -> String? {
        if let range = command.range(of: "\(flag)=") {
            return command[range.upperBound...].split(whereSeparator: \.isWhitespace).first.map(String.init)
        }
        if let range = command.range(of: "\(flag) ") {
            return command[range.upperBound...].split(whereSeparator: \.isWhitespace).first.map(String.init)
        }
        return nil
    }

    private func listeningPorts(pid: Int32) -> [Int] {
        guard let output = command(
            "/usr/sbin/lsof",
            ["-nP", "-iTCP", "-sTCP:LISTEN", "-a", "-p", String(pid), "-Fn"]
        ) else { return [] }
        return Array(Set(output.split(separator: "\n").compactMap { row -> Int? in
            guard row.first == "n", row.contains("127.0.0.1"), let colon = row.lastIndex(of: ":") else { return nil }
            return Int(row[row.index(after: colon)...])
        })).sorted()
    }

    private func command(_ executable: String, _ arguments: [String]) -> String? {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private var cacheURL: URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Reset!/antigravity-quota.json")
    }

    private func cache(_ usage: ProviderUsage) throws {
        try fileManager.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(usage)
        try data.write(to: cacheURL, options: .atomic)
    }

    private func cachedUsage() -> ProviderUsage? {
        guard let data = try? Data(contentsOf: cacheURL) else { return nil }
        return Self.decodeCachedUsage(data)
    }

    static func decodeCachedUsage(_ data: Data, now: Date = Date()) -> ProviderUsage? {
        guard var usage = try? JSONDecoder().decode(ProviderUsage.self, from: data),
              usage.provider == .googleAntigravity, usage.capturedAt <= now else { return nil }
        func valid(_ window: QuotaWindow?) -> QuotaWindow? {
            guard let window else { return nil }
            let end = usage.capturedAt.addingTimeInterval(TimeInterval(window.windowSeconds))
            return now < min(end, window.resetsAt ?? end) ? window : nil
        }
        usage.groups = usage.groups.compactMap { group in
            let five = valid(group.fiveHour)
            let weekly = valid(group.sevenDay)
            guard five != nil || weekly != nil else { return nil }
            return QuotaGroup(name: group.name, fiveHour: five, sevenDay: weekly)
        }
        guard !usage.groups.isEmpty else { return nil }
        usage.isCached = true
        return usage
    }

    private static func flexibleDate(_ value: FlexibleScalar?) -> Date? {
        guard let value else { return nil }
        switch value {
        case .number(let raw):
            return Date(timeIntervalSince1970: raw > 10_000_000_000 ? raw / 1000 : raw)
        case .string(let text):
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = fractional.date(from: text) { return date }
            let plain = ISO8601DateFormatter()
            plain.formatOptions = [.withInternetDateTime]
            if let date = plain.date(from: text) { return date }
            guard let raw = Double(text) else { return nil }
            return Date(timeIntervalSince1970: raw > 10_000_000_000 ? raw / 1000 : raw)
        }
    }

    private static func relativeDate(_ text: String?) -> Date? {
        guard let text else { return nil }
        let pattern = #"(\d+(?:\.\d+)?)\s*(day|hour|minute)s?"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        var seconds = 0.0
        for match in regex.matches(in: text, range: range) {
            guard let amountRange = Range(match.range(at: 1), in: text),
                  let unitRange = Range(match.range(at: 2), in: text),
                  let amount = Double(text[amountRange]) else { continue }
            switch text[unitRange].lowercased() {
            case "day": seconds += amount * 86_400
            case "hour": seconds += amount * 3_600
            default: seconds += amount * 60
            }
        }
        return seconds > 0 ? Date().addingTimeInterval(seconds) : nil
    }
}

private struct CLIQuotaEnvelope: Decodable {
    let status: String
    let response: String?
    let error: String?
    let command: Command?

    struct Command: Decodable {
        let name: String
        let data: QuotaContainer?
    }
}

private struct QuotaEnvelope: Decodable {
    let response: QuotaContainer?
    let summary: QuotaContainer?
    let groups: [QuotaGroupDTO]?
}

private struct QuotaContainer: Decodable {
    let groups: [QuotaGroupDTO]
}

private struct QuotaGroupDTO: Decodable {
    let displayName: String?
    let name: String?
    let buckets: [QuotaBucketDTO]
}

private struct QuotaBucketDTO: Decodable {
    let disabled: Bool?
    let window: String?
    let bucketId: String?
    let displayName: String?
    let description: String?
    let resetTime: FlexibleScalar?
    let remainingFraction: Double?
    let remaining: RemainingDTO?

    var fraction: Double? { remainingFraction ?? remaining?.remainingFraction ?? remaining?.value }
    var searchKey: String {
        [window, bucketId, displayName].compactMap { $0 }.joined(separator: " ").lowercased()
    }
}

private struct RemainingDTO: Decodable {
    let remainingFraction: Double?
    let value: Double?
}

private enum FlexibleScalar: Decodable {
    case string(String)
    case number(Double)

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else {
            self = .string(try container.decode(String.self))
        }
    }
}
