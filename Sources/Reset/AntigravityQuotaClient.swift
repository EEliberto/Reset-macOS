import AppKit
import Foundation

struct AntigravityQuotaClient: Sendable {
    struct Connection: Sendable {
        let pid: Int32
        let port: Int
        let csrfToken: String
        var scheme: String = "https"
    }

    private let cacheURL: URL
    private let discover: @Sendable () async throws -> [Connection]
    private let standalone: GeminiStandaloneReader
    private let load: @Sendable (URLRequest) async throws -> (Data, URLResponse)

    init(
        cacheURL: URL = URL.applicationSupportDirectory.appendingPathComponent("Reset!/antigravity-quota.json"),
        discover: @escaping @Sendable () async throws -> [Connection] = Self.discoverConnections,
        standalone: @escaping @Sendable () async throws -> ProviderUsage = Self.fetchStandalone,
        load: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse) = {
            try await LocalAntigravitySession.shared.data(for: $0)
        }
    ) {
        self.cacheURL = cacheURL
        self.discover = discover
        self.standalone = GeminiStandaloneReader(read: standalone)
        self.load = load
    }

    static func fetchStandalone(
        cli: @Sendable () async throws -> ProviderUsage,
        antigravity: @Sendable () async throws -> ProviderUsage
    ) async throws -> ProviderUsage {
        do {
            return try await cli()
        } catch let cliError {
            try Task.checkCancellation()
            do { return try await antigravity() }
            catch AntigravityBackgroundService.Failure.notInstalled { throw cliError }
        }
    }

    private static func fetchStandalone() async throws -> ProviderUsage {
        try await fetchStandalone(cli: GeminiUsageCommand.fetch) {
            try await AntigravityBackgroundService.fetch()
        }
    }

    func fetch(manual: Bool = false) async throws -> ProviderUsage {
        do {
            let usage: ProviderUsage
            do {
                usage = try await fetchDesktopQuota()
                await standalone.resetFailures()
            } catch {
                try Task.checkCancellation()
                usage = try await standalone.fetch(manual: manual)
            }
            try Task.checkCancellation()
            try? cache(usage)
            return usage
        } catch {
            try Task.checkCancellation()
            if let cached = cachedUsage() { return cached }
            throw error
        }
    }

    private func fetchDesktopQuota() async throws -> ProviderUsage {
        let connections = try await discover()
        var lastError: Error?
        for connection in connections {
            try Task.checkCancellation()
            do {
                var usage = try await Self.summary(connection, forceRefresh: false, load: load)
                if let status = try? await Self.request(
                    connection: connection,
                    path: "exa.language_server_pb.LanguageServerService/GetUserStatus",
                    body: try JSONSerialization.data(withJSONObject: [
                        "metadata": [
                            "ideName": "antigravity",
                            "extensionName": "antigravity",
                            "ideVersion": "unknown",
                            "locale": "en",
                        ],
                    ]), load: load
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

    static func discoverConnections() async throws -> [Connection] {
        guard let processList = command("/bin/ps", ["-ww", "-U", String(getuid()), "-o", "pid=,command="]) else {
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
                    if let connection = hubConnection(pid: pid, port: port) {
                        results.append(connection)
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
            guard Self.isLegacyLanguageServer(line) else { continue }
            let ports = listeningPorts(pid: pid)
            // Antigravity 2.43 publishes the actual port in hub metadata and
            // passes --http_server_port 0 without a command-line CSRF token.
            if let hub = ports.lazy.compactMap({ hubConnection(pid: pid, port: $0) }).first {
                results.append(hub)
                continue
            }
            guard let token = Self.flagValue("--csrf_token", in: line), !token.isEmpty else { continue }
            for port in ports {
                results.append(Connection(pid: pid, port: port, csrfToken: token))
            }
        }
        results.sort {
            // Prefer the Gemini desktop hub over older IDE language servers.
            if $0.scheme != $1.scheme { return $0.scheme == "http" }
            if $0.pid != $1.pid { return $0.pid < $1.pid }
            return $0.port < $1.port
        }
        if results.isEmpty, let hubError { throw hubError }
        return results
    }

    static func hubConnection(pid: Int32, port: Int) -> Connection? {
        let metadata = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity/daemon/hub_\(port).json")
        guard let data = try? Data(contentsOf: metadata),
              let token = hubToken(in: data, pid: pid, port: port) else { return nil }
        return Connection(pid: pid, port: port, csrfToken: token, scheme: "http")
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

    static func summary(
        _ connection: Connection, forceRefresh: Bool,
        load: @Sendable (URLRequest) async throws -> (Data, URLResponse)
    ) async throws -> ProviderUsage {
        let data = try await request(
            connection: connection,
            path: "exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary",
            body: try JSONEncoder().encode(["forceRefresh": forceRefresh]), load: load,
            timeout: forceRefresh ? 15 : 6
        )
        return try parseQuotaSummary(data)
    }

    private static func request(
        connection: Connection, path: String, body: Data,
        load: @Sendable (URLRequest) async throws -> (Data, URLResponse), timeout: TimeInterval = 6
    ) async throws -> Data {
        var request = URLRequest(url: URL(string: "\(connection.scheme)://127.0.0.1:\(connection.port)/\(path)")!)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        request.setValue(connection.csrfToken, forHTTPHeaderField: "X-Codeium-Csrf-Token")
        let (data, response) = try await load(request)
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

    static func parseStandaloneQuota(_ data: Data) throws -> ProviderUsage {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let result = try decoder.decode(UsageReport.self, from: data)
        guard result.status == nil || result.status == "SUCCESS",
              result.command == nil || result.command?.name == "usage" else {
            throw UsageReadError.unavailable("Gemini 额度查询失败")
        }
        return try usage(from: result.command?.data?.groups ?? result.groups ?? [])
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

    static func listeningPorts(pid: Int32) -> [Int] {
        guard let output = command(
            "/usr/sbin/lsof",
            ["-nP", "-iTCP", "-sTCP:LISTEN", "-a", "-p", String(pid), "-Fn"]
        ) else { return [] }
        return Array(Set(output.split(separator: "\n").compactMap { row -> Int? in
            guard row.first == "n", row.contains("127.0.0.1"), let colon = row.lastIndex(of: ":") else { return nil }
            return Int(row[row.index(after: colon)...])
        })).sorted()
    }

    private static func command(_ executable: String, _ arguments: [String]) -> String? {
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

    private func cache(_ usage: ProviderUsage) throws {
        try FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(usage)
        try data.write(to: cacheURL, options: .atomic)
    }

    private func cachedUsage() -> ProviderUsage? {
        guard let data = try? Data(contentsOf: cacheURL) else { return nil }
        return Self.decodeCachedUsage(data)
    }

    static func decodeCachedUsage(_ data: Data, now: Date = Date()) -> ProviderUsage? {
        guard let usage = try? JSONDecoder().decode(ProviderUsage.self, from: data),
              usage.provider == .googleAntigravity else { return nil }
        return usage.cachedSnapshot(now: now)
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

actor GeminiStandaloneReader {
    private let read: @Sendable () async throws -> ProviderUsage
    private var running = false
    private var retryAt: ContinuousClock.Instant?
    private var delay = 60
    private var lastError: UsageReadError?

    init(read: @escaping @Sendable () async throws -> ProviderUsage) {
        self.read = read
    }

    func resetFailures() {
        retryAt = nil
        lastError = nil
        delay = 60
    }

    func fetch(manual: Bool = false) async throws -> ProviderUsage {
        try Task.checkCancellation()
        guard !running else { throw UsageReadError.unavailable("Gemini 额度查询中") }
        if !manual, let retryAt, retryAt > .now, let lastError { throw lastError }
        running = true
        defer { running = false }
        do {
            let usage = try await read()
            resetFailures()
            return usage
        } catch {
            try Task.checkCancellation()
            let failure = error as? UsageReadError ?? .unavailable("暂时无法读取 Gemini 额度")
            if case .notLoggedIn = failure { delay = 900 }
            retryAt = .now.advanced(by: .seconds(delay))
            delay = min(900, delay * 2)
            lastError = failure
            throw failure
        }
    }
}

/// Only the standalone usage subcommand is safe for polling. Never run a prompt or login.
enum GeminiUsageCommand {
    static func fetch() async throws -> ProviderUsage {
        let app = await MainActor.run {
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.GeminiMacOS")
        }
        let paths = [
            "/Applications/Gemini.app/Contents/Helpers/agy",
            app?.appendingPathComponent("Contents/Helpers/agy").path,
            "/opt/homebrew/bin/agy", "/usr/local/bin/agy",
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/agy").path
        ]
        var checked = Set<String>()
        var lastError: Error?
        for path in paths.compactMap({ $0 }) where FileManager.default.isExecutableFile(atPath: path) {
            try Task.checkCancellation()
            let binary = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            guard checked.insert(binary).inserted,
                  let version = try? await run(binary, arguments: ["--version"], timeout: 3),
                  supportsUsage(String(decoding: version, as: UTF8.self)) else { continue }
            do {
                let data = try await run(binary, arguments: ["--log-file", "/dev/null", "usage", "--json"], timeout: 16)
                return try AntigravityQuotaClient.parseStandaloneQuota(data)
            } catch {
                try Task.checkCancellation()
                lastError = error
            }
        }
        if let lastError { throw lastError }
        throw UsageReadError.unavailable("请更新 Gemini 或安装 agy 1.5.22 及以上版本")
    }

    static func supportsUsage(_ version: String) -> Bool {
        let parts = version.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, let major = Int(parts[0]), let minor = Int(parts[1]),
              let patch = Int(parts[2]) else { return false }
        return (major, minor, patch) >= (1, 5, 22)
    }

    // Fail closed if the OS cannot apply these restrictions. agy accesses its
    // own Keychain item via security. It cannot execute open, a shell, or a browser.
    static let profile = """
    (version 1)
    (allow default)
    (deny process-exec (require-not (require-any
        (literal (param "AGY")) (literal "/usr/bin/security"))))
    (deny mach-lookup (global-name "com.apple.coreservices.launchservicesd"))
    """

    private static func run(_ binary: String, arguments: [String], timeout: Int) async throws -> Data {
        try Task.checkCancellation()
        let failure = UsageReadError.unavailable("暂时无法读取 Gemini 额度")
        // An unlinked file avoids pipe backpressure and EOF waits on inherited descriptors.
        guard let file = tmpfile() else { throw failure }
        defer { fclose(file) }
        let output = FileHandle(fileDescriptor: fileno(file), closeOnDealloc: false)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/timeout")
        process.arguments = ["-k", "1", String(timeout), "/usr/bin/sandbox-exec",
                             "-D", "AGY=\(binary)", "-p", profile, binary] + arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = output
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        let status: Int32 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                process.terminationHandler = { finished in
                    continuation.resume(returning: finished.terminationStatus)
                }
                do {
                    try process.run()
                    if Task.isCancelled && process.isRunning { process.terminate() }
                } catch {
                    process.terminationHandler = nil
                    continuation.resume(throwing: failure)
                }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
        try Task.checkCancellation()
        let limit = 1_048_576
        guard try output.seekToEnd() <= limit else { throw failure }
        try output.seek(toOffset: 0)
        let data = try output.read(upToCount: limit) ?? Data()
        guard status == 0 else {
            if String(decoding: data, as: UTF8.self).localizedCaseInsensitiveContains("please sign in") {
                throw UsageReadError.notLoggedIn("请在 Gemini 中登录后重试")
            }
            throw failure
        }
        return data
    }

    static var environment: [String: String] {
        ProcessInfo.processInfo.environment.filter { key, _ in
            ["HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY",
             "http_proxy", "https_proxy", "no_proxy"].contains(key)
        }.merging([
            "AGY_CLI_DISABLE_AUTO_UPDATE": "true", "BROWSER": "/usr/bin/false",
            "NO_BROWSER": "1", "CI": "1", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"
        ]) { _, override in override }
    }
}

private struct UsageReport: Decodable {
    let status: String?
    let groups: [QuotaGroupDTO]?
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
