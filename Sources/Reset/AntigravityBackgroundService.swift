import AppKit
import Security

/// Antigravity Desktop ships a standalone backend, not the Gemini CLI.
/// Start only that backend for one quota request, never the desktop launcher.
enum AntigravityBackgroundService {
    enum Failure: Error { case notInstalled }

    static func fetch() async throws -> ProviderUsage {
        let id = "com.google.antigravity"
        let installed = await MainActor.run {
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
        }
        let appURL = installed ?? URL(fileURLWithPath: "/Applications/Antigravity.app")
        guard let app = Bundle(url: appURL), app.bundleIdentifier == id,
              let version = app.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        else { throw Failure.notInstalled }

        let binary = appURL.appendingPathComponent("Contents/Resources/bin/language_server")
        guard isGoogleHelper(binary) else {
            throw UsageReadError.unavailable("请更新 Antigravity 后重试")
        }
        let token = UUID().uuidString
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        process.arguments = arguments(binary: binary.path, version: version)
        process.environment = GeminiUsageCommand.environment.merging([
            "ANTIGRAVITY_SERVER_CSRF_TOKEN": token,
            "AGY_REQUIRE_AUTHENTICATED_UI_BOOTSTRAP": "1"
        ]) { _, new in new }
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return try await withService(process) { pid in
            let connection = try await waitForHub(pid: pid, token: token)
            try Task.checkCancellation()
            return try await AntigravityQuotaClient.summary(connection, forceRefresh: true) {
                try await LocalAntigravitySession.shared.data(for: $0)
            }
        }
    }

    private static func isGoogleHelper(_ binary: URL) -> Bool {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        let rule = #"anchor apple generic and certificate leaf[subject.OU] = "EQHXZ8M8AV""#
        let flags = SecCSFlags()
        guard SecStaticCodeCreateWithPath(binary as CFURL, flags, &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(rule as CFString, flags, &requirement) == errSecSuccess,
              let requirement else { return false }
        return SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess
    }

    static func arguments(binary: String, version: String) -> [String] {
        // --headless uses a different credential store and initiates interactive login.
        ["-D", "AGY=\(binary)", "-p", GeminiUsageCommand.profile, binary,
         "--standalone", "--exit_on_stdin_close", "--disable_telemetry",
         "--override_ide_name", "antigravity", "--override_ide_version", version,
         "--subclient_type", "hub", "--override_user_agent_name", "antigravity",
         "--http_server_port", "0", "--https_server_port", "0", "--app_data_dir", "antigravity",
         "--api_server_url", "https://generativelanguage.googleapis.com",
         "--cloud_code_endpoint", "https://daily-cloudcode-pa.googleapis.com"]
    }

    private static func waitForHub(pid: Int32, token: String) async throws -> AntigravityQuotaClient.Connection {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        repeat {
            try await Task.sleep(for: .milliseconds(200))
            guard kill(pid, 0) == 0 else { break }
            for port in AntigravityQuotaClient.listeningPorts(pid: pid) {
                if let hub = AntigravityQuotaClient.hubConnection(pid: pid, port: port),
                   hub.csrfToken == token { return hub }
            }
        } while ContinuousClock.now < deadline
        throw UsageReadError.unavailable("无法连接 Antigravity 额度服务")
    }

    static func withService(
        _ process: Process, query: @Sendable (Int32) async throws -> ProviderUsage
    ) async throws -> ProviderUsage {
        try Task.checkCancellation()
        let input = Pipe()
        process.standardInput = input
        try process.run()
        let result: Result<ProviderUsage, Error>
        do {
            try Task.checkCancellation()
            result = .success(try await query(process.processIdentifier))
        } catch {
            result = .failure(error)
        }
        // EOF also shuts down the helper if Reset! exits unexpectedly. Reap
        // before allowing another poll, even when our own task was cancelled.
        try? input.fileHandleForWriting.close()
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while process.isRunning && ContinuousClock.now < deadline {
            // Let the helper remove its discovery file even on cancellation.
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(40)) {
                    continuation.resume()
                }
            }
        }
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    process.waitUntilExit()
                    continuation.resume()
                }
            }
        }
        try Task.checkCancellation()
        return try result.get()
    }
}
