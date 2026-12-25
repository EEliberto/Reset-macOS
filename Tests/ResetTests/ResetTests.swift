import CommonCrypto
import SQLite3
import XCTest
@testable import Reset

final class ResetTests: XCTestCase {
    func testChatGPTSupportsNewAndLegacyCLIPaths() {
        XCTAssertTrue(ProviderKind.chatGPT.applicationPaths.contains("/Applications/ChatGPT.app/Contents/Resources/codex-cli"))
        XCTAssertTrue(ProviderKind.chatGPT.applicationPaths.contains("/Applications/ChatGPT.app/Contents/Resources/codex"))
    }

    func testChatGPTDesktopDetectionSurvivesCLIRemovalAndRejectsClassic() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for (name, identifier, expected) in [
            ("Renamed", "com.openai.codex", true),
            ("Classic", "com.openai.chat", false)
        ] {
            let app = root.appendingPathComponent("\(name).app")
            let contents = app.appendingPathComponent("Contents")
            let executable = contents.appendingPathComponent("MacOS/Desktop")
            try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
            let plist = try PropertyListSerialization.data(fromPropertyList: [
                "CFBundleIdentifier": identifier,
                "CFBundleExecutable": "Desktop",
                "CFBundlePackageType": "APPL"
            ], format: .xml, options: 0)
            try plist.write(to: contents.appendingPathComponent("Info.plist"))
            try Data("#!/bin/sh\n".utf8).write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
            XCTAssertEqual(AgentDetector.desktopExecutablePath(at: app, for: .chatGPT), expected ? executable.path : nil)
            try FileManager.default.removeItem(at: executable)
            XCTAssertNil(AgentDetector.desktopExecutablePath(at: app, for: .chatGPT))
        }
    }

    func testGeminiKeepsLegacyIdentityAndSupportsBothApps() throws {
        let provider = ProviderKind.googleAntigravity
        XCTAssertEqual(provider.title, "Gemini")
        XCTAssertEqual(provider.iconResource, "gemini")
        XCTAssertEqual(try JSONDecoder().decode(ProviderKind.self, from: Data(#""antigravity""#.utf8)), provider)
        XCTAssertTrue(provider.applicationPaths.contains("/Applications/Gemini.app/Contents/MacOS/Gemini"))
        XCTAssertTrue(provider.applicationPaths.contains("/Applications/Antigravity.app/Contents/MacOS/Antigravity"))
        XCTAssertTrue(provider.desktopBundleIdentifiers.contains("com.google.GeminiMacOS"))
        XCTAssertEqual(Set(ProviderKind.allCases.map(\.rawValue)), ["chatgpt", "cc", "cursor", "antigravity"])
    }

    func testGeminiHubDiscoveryRejectsUnrelatedProcessesAndInvalidPorts() {
        let prefix = "123 /Applications/Gemini.app/Contents/Helpers/agy --hub "
        XCTAssertEqual(AntigravityQuotaClient.geminiHubPort(in: prefix + "--hub-port=52078"), 52078)
        XCTAssertEqual(AntigravityQuotaClient.geminiHubPort(in: prefix + "--hub-port 52078"), 52078)
        XCTAssertNil(AntigravityQuotaClient.geminiHubPort(in: prefix + "--hub-port=70000"))
        XCTAssertNil(AntigravityQuotaClient.geminiHubPort(in: prefix + "--hub-port=0"))
        XCTAssertNil(AntigravityQuotaClient.geminiHubPort(in: "/tmp/agy --hub --hub-port=52078"))
        XCTAssertNil(AntigravityQuotaClient.geminiHubPort(in: prefix.replacingOccurrences(of: "--hub ", with: "") + "--hub-port=52078"))
        XCTAssertTrue(AntigravityQuotaClient.isLegacyLanguageServer("/Applications/Antigravity.app/Contents/Resources/language_server_macos_arm"))
        XCTAssertTrue(AntigravityQuotaClient.isLegacyLanguageServer("/Applications/Antigravity IDE.app/Contents/Resources/language_server"))
        XCTAssertFalse(AntigravityQuotaClient.isLegacyLanguageServer("/Applications/Other.app/language_server"))
    }

    func testGeminiHubConfigParsing() {
        let html = #"<script>window.__APP_CONFIG__ = {"productName":"antigravity","csrfToken":"test-token","devMode":false};</script>"#
        XCTAssertEqual(AntigravityQuotaClient.hubCSRFToken(in: Data(html.utf8)), "test-token")
        XCTAssertNil(AntigravityQuotaClient.hubCSRFToken(in: Data(#"window.__APP_CONFIG__ = {"csrfToken":""};"#.utf8)))
        XCTAssertNil(AntigravityQuotaClient.hubCSRFToken(in: Data("not a config".utf8)))
    }

    func testRetiredGrokHookCleanupPreservesCustomHooks() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let hook = home.appendingPathComponent(".grok/hooks/reset-build-notifications.json")
        let script = home.appendingPathComponent("Library/Application Support/Reset!/Integrations/grok-build-hook.sh")
        try FileManager.default.createDirectory(at: hook.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: script.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("test".utf8).write(to: script)
        let custom = Data(#"{"hooks":{"Stop":[]}}"#.utf8)
        try custom.write(to: hook)
        try RetiredIntegrationCleanup.removeGrokHook(home: home)
        XCTAssertEqual(try Data(contentsOf: hook), custom)
        XCTAssertTrue(FileManager.default.fileExists(atPath: script.path))
        let handler: [String: Any] = ["hooks": [["type": "command", "command": "'" + script.path + "'", "timeout": 5]]]
        try JSONSerialization.data(withJSONObject: ["hooks": ["Stop": [handler], "StopFailure": [handler]]]).write(to: hook)
        try RetiredIntegrationCleanup.removeGrokHook(home: home)
        XCTAssertFalse(FileManager.default.fileExists(atPath: hook.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: script.path))
    }

    func testClaudeDesktopIsSupportedWithoutCLI() throws {
        XCTAssertEqual(ProviderKind.claudeCode.title, "Claude")
        XCTAssertEqual(ProviderKind.claudeCode.rawValue, "cc")
        XCTAssertTrue(ProviderKind.claudeCode.applicationPaths.contains("/Applications/Claude.app/Contents/MacOS/Claude"))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("Claude.app")
        let executable = app.appendingPathComponent("Contents/MacOS/Claude")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: [
            "CFBundleIdentifier": "com.anthropic.claudefordesktop",
            "CFBundleExecutable": "Claude", "CFBundlePackageType": "APPL"
        ], format: .xml, options: 0).write(to: app.appendingPathComponent("Contents/Info.plist"))
        try Data("#!/bin/sh\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        XCTAssertEqual(AgentDetector.desktopExecutablePath(at: app, for: .claudeCode), executable.path)
        XCTAssertNil(AgentDetector.desktopExecutablePath(at: app, for: .chatGPT))
    }

    func testOnlyExplicitFreeClaudePlanRequiresSubscription() {
        XCTAssertThrowsError(try LiveUsageReader.validateClaudeSubscription(" Free ")) { error in
            guard case UsageReadError.subscriptionRequired = error else {
                return XCTFail("Expected subscription-required error")
            }
        }
        for plan in [nil, "", "pro", "max", "team", "enterprise", "unknown"] as [String?] {
            XCTAssertNoThrow(try LiveUsageReader.validateClaudeSubscription(plan))
        }
        XCTAssertEqual(AgentState.needsSubscription.title, "需订阅")
    }

    func testClaudeWeeklyOnlyAndExtraUsage() throws {
        let partial = Data(#"{"five_hour":null,"seven_day":{"utilization":43,"resets_at":"2026-12-31T00:00:00Z"},"extra_usage":{"is_enabled":false,"utilization":0}}"#.utf8)
        let week = try LiveUsageReader.parseClaude(partial)
        XCTAssertNil(week.fiveHour)
        XCTAssertEqual(week.sevenDay?.remaining, 57)
        XCTAssertNotNil(week.sevenDay?.resetsAt)
        XCTAssertNil(week.api)
        let fallback = Data(#"{"five_hour":{"utilization":false},"seven_day_oauth_apps":{"utilization":0,"resets_at":1800000000000},"extra_usage":{"is_enabled":true,"used_credits":20,"monthly_limit":80}}"#.utf8)
        let result = try LiveUsageReader.parseClaude(fallback)
        XCTAssertNil(result.fiveHour)
        XCTAssertEqual(result.sevenDay?.remaining, 100)
        XCTAssertEqual(result.sevenDay?.resetsAt?.timeIntervalSince1970, 1_800_000_000)
        XCTAssertEqual(result.api?.remaining, 75)
        XCTAssertThrowsError(try LiveUsageReader.parseClaude(Data(#"{"five_hour":null,"seven_day":null}"#.utf8)))
    }

    @MainActor
    func testClaudeDoesNotPollForFreeExpiredOrMissingPermission() async throws {
        let reader = ClaudeQuotaReader()
        let logins: [ClaudeCredential.OAuth] = [
            .init(accessToken: "test", subscriptionType: "Free"),
            .init(accessToken: "test", subscriptionType: "max", expiresAt: 1_600_000_000_000),
            .init(accessToken: "test", subscriptionType: "pro", scopes: ["user:inference"])
        ]
        for (index, login) in logins.enumerated() {
            do {
                _ = try await reader.fetch(login) { _ in
                    XCTFail("Must not make a network request")
                    throw URLError(.badURL)
                }
                XCTFail("Expected failure")
            } catch let error as UsageReadError {
                switch (index, error) {
                case (0, .subscriptionRequired), (1, .unauthorized), (2, .unavailable): break
                default: XCTFail("Incorrect account status")
                }
            }
        }
    }

    @MainActor
    func testClaudeRetryAfterCacheExpiryAndAccountSwitch() async throws {
        let reader = ClaudeQuotaReader()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let login = ClaudeCredential.OAuth(accessToken: "one", subscriptionType: "pro")
        let data = Data(#"{"five_hour":{"utilization":15,"resets_at":1800000050},"seven_day":{"utilization":8}}"#.utf8)
        let live = try await reader.fetch(login, now: now) { request in
            (data, try XCTUnwrap(HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 200, httpVersion: nil, headerFields: nil)))
        }
        let offline = try await reader.fetch(login, now: now.addingTimeInterval(1)) { _ in
            throw URLError(.notConnectedToInternet)
        }
        XCTAssertEqual(offline.isCached, true)
        XCTAssertEqual(offline.fiveHour, live.fiveHour)
        let limited = try await reader.fetch(login, now: now.addingTimeInterval(2)) { request in
            (Data(), try XCTUnwrap(HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 429, httpVersion: nil,
                                                 headerFields: ["Retry-After": "120"])))
        }
        XCTAssertEqual(limited.isCached, true)
        let waiting = try await reader.fetch(login, now: now.addingTimeInterval(90)) { _ in
            XCTFail("Retry-After ignored")
            throw URLError(.badURL)
        }
        XCTAssertNil(waiting.fiveHour)
        XCTAssertEqual(waiting.sevenDay, live.sevenDay)
        XCTAssertEqual(waiting.capturedAt, now)
        do {
            _ = try await reader.fetch(login, now: now.addingTimeInterval(123)) { request in
                (Data(), try XCTUnwrap(HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 401, httpVersion: nil, headerFields: nil)))
            }
            XCTFail("Authentication failure must not return cached usage")
        } catch UsageReadError.unauthorized {}
        _ = try await reader.fetch(login, now: now.addingTimeInterval(124)) { request in
            (data, try XCTUnwrap(HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 200, httpVersion: nil, headerFields: nil)))
        }
        do {
            _ = try await reader.fetch(.init(accessToken: "two", subscriptionType: "pro"), now: now.addingTimeInterval(125)) { _ in
                throw URLError(.notConnectedToInternet)
            }
            XCTFail("Do not reuse another account's cache")
        } catch is URLError {}
    }

    func testReminderQueueTracksEarlierAndLaterOfficialDeadlines() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let old = now.addingTimeInterval(3600)
        func window(_ date: Date, _ duration: Int) -> QuotaWindow {
            QuotaWindow(utilization: 90, resetsAt: date, windowSeconds: duration)
        }
        var usage = ProviderUsage(provider: .chatGPT, fiveHour: window(old, 18_000),
                                  sevenDay: window(old, 604_800), capturedAt: now)
        func plan(_ pending: Set<String>) -> ResetReminderPlan {
            let status = AgentStatus(provider: .chatGPT, state: .connected, usage: usage)
            return ResetReminderPlan(statuses: [status], enabled: [.chatGPT], pending: pending, now: now)
        }
        let original = Set(plan([]).toSchedule.map(\.id))
        XCTAssertEqual(original.count, 2)
        usage.fiveHour?.resetsAt = old.addingTimeInterval(-60)
        usage.sevenDay?.resetsAt = old.addingTimeInterval(120)
        let revised = plan(original.union(["reset.low.chatgpt.unrelated"]))
        XCTAssertEqual(Set(revised.obsolete), original)
        XCTAssertEqual(Set(revised.toSchedule.map(\.resetAt)), [old.addingTimeInterval(-60), old.addingTimeInterval(120)])
        let current = Set(revised.toSchedule.map(\.id))
        XCTAssertTrue(plan(current).toSchedule.isEmpty)
        XCTAssertTrue(plan(current).obsolete.isEmpty)
        XCTAssertEqual(plan([]).toSchedule.count, 2) // Center lost the pending requests.
        usage.fiveHour?.utilization = 0
        usage.sevenDay = nil
        XCTAssertEqual(Set(plan(current).obsolete), current)
        XCTAssertTrue(plan(current).toSchedule.isEmpty)
    }

    func testGroupedRemindersRespectWeeklyExhaustionAndMissingGroups() {
        let now = Date()
        let window = QuotaWindow(utilization: 90, resetsAt: now.addingTimeInterval(3600), windowSeconds: 18_000)
        var weekly = window
        weekly.windowSeconds = 604_800
        let group = QuotaGroup(name: "Gemini Models", fiveHour: window, sevenDay: weekly)
        var usage = ProviderUsage(provider: .googleAntigravity, capturedAt: now, groups: [group])
        func plan(_ pending: Set<String>, _ state: AgentState = .connected, enabled: Set<ProviderKind> = [.googleAntigravity]) -> ResetReminderPlan {
            let status = AgentStatus(provider: .googleAntigravity, state: state, usage: usage)
            return ResetReminderPlan(statuses: [status], enabled: enabled, pending: pending, now: now)
        }
        let reminders = plan([]).toSchedule
        let ids = Set(reminders.map(\.id))
        XCTAssertEqual(ids.count, 2)
        XCTAssertTrue(plan(ids, .unavailable).obsolete.isEmpty)
        XCTAssertTrue(plan(ids, .cached).obsolete.isEmpty)
        XCTAssertEqual(Set(plan(ids, enabled: []).obsolete), ids)
        usage.groups[0].sevenDay?.utilization = 100
        XCTAssertEqual(plan(ids).obsolete, reminders.filter { $0.periodName == "5 小时额度" }.map(\.id))
        usage.groups[0].name = "Claude models"
        XCTAssertEqual(Set(plan(ids).obsolete), ids)
        XCTAssertEqual(plan(ids).toSchedule.map(\.quotaName), ["Claude models"])
    }

    func testQuotaRemaining() {
        let window = QuotaWindow(utilization: 37, resetsAt: nil, windowSeconds: 300)
        XCTAssertEqual(window.remaining, 63)
    }

    func testUnusedQuotaDoesNotHaveActiveResetWindow() {
        let unused = QuotaWindow(utilization: 0, resetsAt: Date().addingTimeInterval(18_000), windowSeconds: 18_000)
        let used = QuotaWindow(utilization: 1, resetsAt: Date().addingTimeInterval(18_000), windowSeconds: 18_000)
        let depleted = QuotaWindow(utilization: 100, resetsAt: Date().addingTimeInterval(18_000), windowSeconds: 18_000)
        XCTAssertFalse(unused.hasActiveResetWindow)
        XCTAssertTrue(used.hasActiveResetWindow)
        XCTAssertFalse(unused.isDepleted)
        XCTAssertFalse(used.isDepleted)
        XCTAssertTrue(depleted.isDepleted)
    }

    func testSessionQuotaTransitionMatchesCodexBar() {
        XCTAssertEqual(SessionQuotaNotificationLogic.transition(previousRemaining: nil, currentRemaining: 0), .none)
        XCTAssertEqual(SessionQuotaNotificationLogic.transition(previousRemaining: 12, currentRemaining: 0), .depleted)
        XCTAssertEqual(SessionQuotaNotificationLogic.transition(previousRemaining: 0, currentRemaining: 5), .restored)
        XCTAssertEqual(SessionQuotaNotificationLogic.transition(previousRemaining: 0, currentRemaining: 0.00001), .none)
        XCTAssertEqual(SessionQuotaNotificationLogic.transition(previousRemaining: 10, currentRemaining: 9), .none)
    }

    func testOnlyDepletedSessionWindowsScheduleRestoreReminders() {
        let depleted = QuotaWindow(utilization: 100, resetsAt: Date().addingTimeInterval(3_600), windowSeconds: 18_000)
        let critical = QuotaWindow(utilization: 85, resetsAt: Date().addingTimeInterval(3_600), windowSeconds: 18_000)
        let lightlyUsed = QuotaWindow(utilization: 1, resetsAt: Date().addingTimeInterval(3_600), windowSeconds: 18_000)
        let weeklyCritical = QuotaWindow(utilization: 90, resetsAt: Date().addingTimeInterval(3_600), windowSeconds: 7 * 86_400)
        let weeklyLight = QuotaWindow(utilization: 1, resetsAt: Date().addingTimeInterval(3_600), windowSeconds: 7 * 86_400)
        XCTAssertTrue(SessionQuotaNotificationLogic.shouldScheduleRestoreReminder(window: depleted))
        XCTAssertTrue(SessionQuotaNotificationLogic.shouldScheduleRestoreReminder(window: critical))
        XCTAssertFalse(SessionQuotaNotificationLogic.shouldScheduleRestoreReminder(window: lightlyUsed))
        XCTAssertTrue(SessionQuotaNotificationLogic.shouldScheduleRestoreReminder(window: weeklyCritical))
        XCTAssertFalse(SessionQuotaNotificationLogic.shouldScheduleRestoreReminder(window: weeklyLight))
    }

    func testRestoreNotifyRequiresCriticalPriorRemaining() {
        XCTAssertTrue(SessionQuotaNotificationLogic.shouldNotifyRestore(previousRemaining: 0, currentRemaining: 100))
        XCTAssertTrue(SessionQuotaNotificationLogic.shouldNotifyRestore(previousRemaining: 15, currentRemaining: 100))
        XCTAssertTrue(SessionQuotaNotificationLogic.shouldNotifyRestore(previousRemaining: 20, currentRemaining: 100))
        XCTAssertFalse(SessionQuotaNotificationLogic.shouldNotifyRestore(previousRemaining: 21, currentRemaining: 100))
        XCTAssertFalse(SessionQuotaNotificationLogic.shouldNotifyRestore(previousRemaining: 1, currentRemaining: 5))
        XCTAssertFalse(SessionQuotaNotificationLogic.shouldNotifyRestore(previousRemaining: nil, currentRemaining: 100))
    }

    func testLowQuotaAlertOnlyFiresOnThresholdEntry() {
        XCTAssertTrue(LowQuotaNotificationLogic.shouldNotify(previousRemaining: nil, currentRemaining: 20))
        XCTAssertTrue(LowQuotaNotificationLogic.shouldNotify(previousRemaining: 21, currentRemaining: 20))
        XCTAssertFalse(LowQuotaNotificationLogic.shouldNotify(previousRemaining: 20, currentRemaining: 19))
        XCTAssertFalse(LowQuotaNotificationLogic.shouldNotify(previousRemaining: 50, currentRemaining: 49))
    }

    func testZeroAPICreditsAreNotDisplayable() {
        let emptyAPI = QuotaWindow(utilization: 100, resetsAt: nil, windowSeconds: 0)
        let usage = ProviderUsage(
            provider: .chatGPT,
            fiveHour: nil,
            sevenDay: nil,
            monthly: nil,
            capturedAt: Date(),
            aiCredits: 0,
            api: emptyAPI
        )
        XCTAssertNil(usage.displayableAPIWindow)
        XCTAssertNil(usage.displayableAICredits)
    }

    func testAntigravityQuotaSummaryParsesFiveHourAndWeeklyBuckets() throws {
        let data = Data(
            """
            {
              "response": {
                "groups": [{
                  "displayName": "Claude models",
                  "buckets": [
                    {"bucketId":"session-five-hour","remainingFraction":0.72,"resetTime":"2026-07-18T12:00:00Z"},
                    {"bucketId":"weekly-limit","remaining":{"remainingFraction":0.41},"resetTime":1784376000000}
                  ]
                }, {
                  "displayName": "Gemini models",
                  "buckets": [
                    {"bucketId":"gemini-5h","remaining":{"value":0.9}},
                    {"bucketId":"gemini-week","remainingFraction":0.8}
                  ]
                }]
              }
            }
            """.utf8
        )
        let usage = try AntigravityQuotaClient.parseQuotaSummary(data)
        XCTAssertEqual(usage.groups.map(\.name), ["Claude models", "Gemini models"])
        XCTAssertEqual(usage.groups[0].fiveHour?.remaining ?? -1, 72, accuracy: 0.001)
        XCTAssertEqual(usage.groups[0].sevenDay?.remaining ?? -1, 41, accuracy: 0.001)
        XCTAssertNotNil(usage.groups[0].sevenDay?.resetsAt)
        XCTAssertEqual(usage.groups[1].fiveHour?.remaining ?? -1, 90, accuracy: 0.001)
        XCTAssertEqual(usage.groups[1].sevenDay?.remaining ?? -1, 80, accuracy: 0.001)
    }

    func testAntigravityDisabledBucketsAreIgnored() throws {
        let data = Data(
            """
            {"groups":[{"displayName":"Gemini","buckets":[
              {"bucketId":"5h","disabled":true,"remainingFraction":0.1},
              {"bucketId":"five-hour","remainingFraction":0.6}
            ]}]}
            """.utf8
        )
        let usage = try AntigravityQuotaClient.parseQuotaSummary(data)
        XCTAssertEqual(usage.groups.first?.fiveHour?.remaining ?? -1, 60, accuracy: 0.001)
    }

    func testAntigravityExplicitWindowFieldIsRecognized() throws {
        let data = Data(
            """
            {"summary":{"groups":[{"displayName":"Claude/GPT","buckets":[
              {"bucketId":"primary","window":"5h","remainingFraction":0.55},
              {"bucketId":"secondary","window":"weekly","remainingFraction":0.25}
            ]}]}}
            """.utf8
        )
        let usage = try AntigravityQuotaClient.parseQuotaSummary(data)
        XCTAssertEqual(usage.groups.first?.fiveHour?.remaining ?? -1, 55, accuracy: 0.001)
        XCTAssertEqual(usage.groups.first?.sevenDay?.remaining ?? -1, 25, accuracy: 0.001)
    }

    func testGeminiHubMetadataMatchesRunningService() {
        let data = Data(#"{"pid":42,"httpPort":1234,"csrfToken":"test"}"#.utf8)
        XCTAssertEqual(AntigravityQuotaClient.hubToken(in: data, pid: 42, port: 1234), "test")
        XCTAssertNil(AntigravityQuotaClient.hubToken(in: data, pid: 43, port: 1234))
        XCTAssertNil(AntigravityQuotaClient.hubToken(in: data, pid: 42, port: 1235))
    }

    func testAntigravityWeeklyOnlyAtZero() throws {
        let data = Data(#"""
            {"response":{"groups":[
              {"displayName":"Gemini Models","buckets":[
                {"window":"weekly","remainingFraction":0,"description":"Resets in five days"},
                {"window":"5h","disabled":true,"remainingFraction":1}]},
              {"displayName":"Claude models","buckets":[{"window":"weekly","disabled":true}]}
            ]}}
            """#.utf8)
        let groups = try AntigravityQuotaClient.parseQuotaSummary(data).groups
        XCTAssertEqual(groups.map(\.name), ["Gemini Models"])
        XCTAssertNil(groups[0].fiveHour)
        XCTAssertEqual(groups[0].sevenDay?.remaining, 0)
    }

    @MainActor
    func testGeminiUsesLocalSummaryThenKeepsOriginalSnapshotAcrossOutage() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = directory.appendingPathComponent("quota.json")
        let hub = AntigravityQuotaClient.Connection(pid: 42, port: 1234, csrfToken: "test", scheme: "http")
        let local = AntigravityQuotaClient(cacheURL: cache, discover: { [hub] in [hub] }, standalone: {
            XCTFail("Do not run the CLI when the desktop summary is available")
            throw URLError(.notConnectedToInternet)
        }) { request in
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(url.host, "127.0.0.1")
            XCTAssertEqual(url.port, hub.port)
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Codeium-Csrf-Token"), hub.csrfToken)
            if url.lastPathComponent == "GetUserStatus" { throw URLError(.timedOut) }
            XCTAssertEqual(url.lastPathComponent, "RetrieveUserQuotaSummary")
            XCTAssertEqual(request.httpBody, Data(#"{"forceRefresh":false}"#.utf8))
            let data = Data(#"{"groups":[{"name":"Gemini","buckets":[{"window":"5h","remainingFraction":0.7}]}]}"#.utf8)
            return (data, try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
        }
        let live = try await local.fetch()
        XCTAssertEqual(live.groups.first?.fiveHour?.remaining, 70)
        XCTAssertNotEqual(live.isCached, true)

        let offline = AntigravityQuotaClient(cacheURL: cache, discover: { [hub] in [hub] }, standalone: {
            throw URLError(.notConnectedToInternet)
        }) { request in
            XCTAssertEqual(request.url?.host, "127.0.0.1")
            throw URLError(.timedOut)
        }
        for _ in 0..<300 {
            let cached = try await offline.fetch()
            XCTAssertEqual(cached.isCached, true)
            XCTAssertEqual(cached.capturedAt, live.capturedAt)
            XCTAssertEqual(cached.groups, live.groups)
        }
        let recovered = try await local.fetch()
        XCTAssertNotEqual(recovered.isCached, true)
    }

    @MainActor
    func testGeminiWithoutRunningServiceOrCacheStaysUnavailable() async throws {
        let cache = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let client = AntigravityQuotaClient(cacheURL: cache, discover: { [] }, standalone: {
            throw UsageReadError.unavailable("Offline")
        }) { _ in
            XCTFail("No requests without a running service")
            throw URLError(.notConnectedToInternet)
        }
        do {
            _ = try await client.fetch()
            XCTFail("Expected unavailable")
        } catch UsageReadError.unavailable {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path))
    }

    @MainActor
    func testGeminiRejectsSignInRedirect() async throws {
        let session = LocalAntigravitySession.shared
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:1234/"))
        let login = try XCTUnwrap(URL(string: "https://example.invalid/login"))
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil,
                                                     headerFields: ["Location": login.absoluteString]))
        let task = session.dataTask(with: url)
        defer { task.cancel() }
        let redirect = await withCheckedContinuation { continuation in
            LocalAntigravitySession.delegate.urlSession(
                session, task: task, willPerformHTTPRedirection: response, newRequest: URLRequest(url: login)
            ) { continuation.resume(returning: $0) }
        }
        XCTAssertNil(redirect)
    }

    func testGeminiOnlySupportsDedicatedUsageVersions() {
        XCTAssertFalse(GeminiUsageCommand.supportsUsage("1.1.4"))
        XCTAssertFalse(GeminiUsageCommand.supportsUsage("1.5.21"))
        XCTAssertFalse(GeminiUsageCommand.supportsUsage("unknown"))
        XCTAssertTrue(GeminiUsageCommand.supportsUsage("1.5.22"))
        XCTAssertTrue(GeminiUsageCommand.supportsUsage("1.6.3\n"))
    }

    @MainActor
    func testGeminiStandaloneUsageWorksWithBothDesktopAppsClosed() async throws {
        let cache = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cache) }
        let report = Data(#"""
        {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
            {"name":"Gemini Models","buckets":[
                {"window":"weekly","remaining_fraction":0.75},
                {"window":"5h","remaining_fraction":0,"reset_time":"2031-12-25T15:25:11Z"}
            ]}
        ]}}}
        """#.utf8)
        let client = AntigravityQuotaClient(cacheURL: cache, discover: { [] }, standalone: {
            try AntigravityQuotaClient.parseStandaloneQuota(report)
        })
        let live = try await client.fetch()
        XCTAssertNotEqual(live.isCached, true)
        XCTAssertEqual(live.groups.first?.fiveHour?.remaining, 0)
        XCTAssertNotNil(live.groups.first?.fiveHour?.resetsAt)
        XCTAssertEqual(live.groups.first?.sevenDay?.remaining, 75)
        let offline = AntigravityQuotaClient(cacheURL: cache, discover: { [] }, standalone: {
            throw URLError(.notConnectedToInternet)
        })
        let cached = try await offline.fetch()
        XCTAssertEqual(cached.isCached, true)
        XCTAssertEqual(cached.groups, live.groups)
    }

    @MainActor
    func testAntigravityOnlyForcesRefreshBeforeReturningCachedQuota() async throws {
        let cache = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cache) }
        let old = ProviderUsage(provider: .googleAntigravity, capturedAt: Date().addingTimeInterval(-60), groups: [
            QuotaGroup(name: "Gemini", fiveHour: QuotaWindow(utilization: 20, resetsAt: Date().addingTimeInterval(-1), windowSeconds: 18000),
                       sevenDay: QuotaWindow(utilization: 0, resetsAt: nil, windowSeconds: 604800))
        ])
        try JSONEncoder().encode(old).write(to: cache)
        let reader = AntigravityQuotaClient(cacheURL: cache, discover: { [] }, standalone: {
            try await AntigravityQuotaClient.fetchStandalone(cli: {
                throw UsageReadError.unavailable("No CLI")
            }, antigravity: {
                let hub = AntigravityQuotaClient.Connection(pid: 1, port: 9876, csrfToken: "test", scheme: "http")
                return try await AntigravityQuotaClient.summary(hub, forceRefresh: true) { request in
                    XCTAssertEqual(request.httpBody, Data(#"{"forceRefresh":true}"#.utf8))
                    let data = Data(#"{"response":{"groups":[{"name":"Gemini","buckets":[{"window":"5h","remainingFraction":0.8},{"window":"weekly","remainingFraction":0.5}]}]}}"#.utf8)
                    let response = HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 200, httpVersion: nil, headerFields: nil)
                    return (data, try XCTUnwrap(response))
                }
            })
        })
        let usage = try await reader.fetch()
        XCTAssertNotEqual(usage.isCached, true)
        XCTAssertEqual(usage.groups.first?.fiveHour?.remaining, 80)
        XCTAssertEqual(usage.groups.first?.sevenDay?.remaining, 50)
        XCTAssertEqual(AntigravityQuotaClient.decodeCachedUsage(try Data(contentsOf: cache))?.groups, usage.groups)
    }

    func testAntigravityDoesNotStartLoginOrExposeTokenInArguments() {
        let args = AntigravityBackgroundService.arguments(binary: "/test/language_server", version: "2.43.1")
        XCTAssertTrue(args.contains("--exit_on_stdin_close"))
        XCTAssertTrue(args.contains("--standalone"))
        XCTAssertTrue(args.contains(GeminiUsageCommand.profile))
        XCTAssertFalse(args.contains("--headless"))
        XCTAssertFalse(args.contains("--csrf_token"))
        XCTAssertFalse(args.contains("login"))
    }

    @MainActor
    func testBackgroundHelperReapedAfterTimeoutAndCancellation() async throws {
        let stalled = Process()
        stalled.executableURL = URL(fileURLWithPath: "/bin/sleep")
        stalled.arguments = ["15"]
        do {
            _ = try await AntigravityBackgroundService.withService(stalled) { _ in
                throw URLError(.timedOut)
            }
            XCTFail("Expected timeout")
        } catch let error as URLError { XCTAssertEqual(error.code, .timedOut) }
        XCTAssertFalse(stalled.isRunning)

        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/cat")
        child.standardOutput = FileHandle.nullDevice
        let task = Task { @concurrent in
            try await AntigravityBackgroundService.withService(child) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                throw CancellationError()
            }
        }
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        XCTAssertFalse(child.isRunning)
        XCTAssertEqual(child.terminationStatus, 0)
    }

    @MainActor
    func testSilentFailureBacksOffAndAllowsManualRetry() async throws {
        actor Counter {
            var calls = 0
            func read() throws -> ProviderUsage {
                calls += 1
                throw UsageReadError.notLoggedIn("Signed out")
            }
        }
        let counter = Counter()
        let reader = GeminiStandaloneReader { try await counter.read() }
        for _ in 0..<300 {
            do {
                _ = try await reader.fetch()
                XCTFail("Unexpected quota")
            } catch UsageReadError.notLoggedIn {}
        }
        let afterAutomatic = await counter.calls
        XCTAssertEqual(afterAutomatic, 1)
        _ = try? await reader.fetch(manual: true)
        let afterManual = await counter.calls
        XCTAssertEqual(afterManual, 2)
    }

    func testChatGPTCacheKeepsBothWindowsAndIsolatesAccounts() throws {
        let cache = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cache) }
        let first = ChatGPTQuotaCache(accountID: "first", url: cache)
        let other = ChatGPTQuotaCache(accountID: "other", url: cache)
        let now = Date()
        try first.save(ProviderUsage(provider: .chatGPT,
            fiveHour: QuotaWindow(utilization: 30, resetsAt: now.addingTimeInterval(120), windowSeconds: 18000),
            sevenDay: QuotaWindow(utilization: 60, resetsAt: nil, windowSeconds: 604800), capturedAt: now))
        XCTAssertNil(other.load())
        let cached = try XCTUnwrap(first.load(now: now.addingTimeInterval(60)))
        XCTAssertEqual(cached.fiveHour?.remaining, 70)
        XCTAssertEqual(cached.sevenDay?.remaining, 40)
        XCTAssertEqual(cached.isCached, true)
        let later = try XCTUnwrap(first.load(now: now.addingTimeInterval(121)))
        XCTAssertNil(later.fiveHour)
        XCTAssertEqual(later.fiveHourPending, true)
        XCTAssertEqual(later.sevenDay?.remaining, 40)
    }

    func testExpiredShortWindowDoesNotHideCachedWeeklyQuota() throws {
        let now = Date()
        let usage = ProviderUsage(provider: .googleAntigravity, capturedAt: now.addingTimeInterval(-60), groups: [
            QuotaGroup(name: "Gemini Models", fiveHour: QuotaWindow(utilization: 90, resetsAt: now, windowSeconds: 18_000),
                       sevenDay: QuotaWindow(utilization: 20, resetsAt: now.addingTimeInterval(1800), windowSeconds: 604_800))
        ])
        let cached = AntigravityQuotaClient.decodeCachedUsage(try JSONEncoder().encode(usage), now: now)
        XCTAssertEqual(cached?.isCached, true)
        XCTAssertNil(cached?.groups.first?.fiveHour)
        XCTAssertEqual(cached?.groups.first?.fiveHourPending, true)
        XCTAssertEqual(cached?.groups.first?.sevenDay?.remaining, 80)
    }

    func testAntigravityCacheOnlyWithinOriginalWindow() throws {
        let captured = Date(timeIntervalSince1970: 1_800_000_000)
        let reset = captured.addingTimeInterval(3600)
        var usage = ProviderUsage(provider: .googleAntigravity, capturedAt: captured, groups: [
            QuotaGroup(name: "Gemini Models", sevenDay: QuotaWindow(utilization: 15, resetsAt: reset,
                                                                    windowSeconds: 604_800))
        ])
        let data = try JSONEncoder().encode(usage)
        let snapshot = AntigravityQuotaClient.decodeCachedUsage(data, now: captured)
        XCTAssertEqual(snapshot?.isCached, true)
        XCTAssertEqual(snapshot?.capturedAt, captured)
        XCTAssertNil(AntigravityQuotaClient.decodeCachedUsage(data, now: reset))
        usage.groups[0].sevenDay?.resetsAt = nil
        XCTAssertNil(AntigravityQuotaClient.decodeCachedUsage(try JSONEncoder().encode(usage),
                                                              now: captured.addingTimeInterval(30 * 86_400)))
    }

    func testUpdateVersionComparisonHandlesDateStyleTags() {
        XCTAssertTrue(AppUpdateChecker.isRemoteVersionNewer("270718", than: "260713"))
        XCTAssertTrue(AppUpdateChecker.isRemoteVersionNewer("v270719", than: "270718"))
        XCTAssertFalse(AppUpdateChecker.isRemoteVersionNewer("270718", than: "270718"))
        XCTAssertFalse(AppUpdateChecker.isRemoteVersionNewer("260713", than: "270718"))
        XCTAssertEqual(AppUpdateChecker.normalizeVersion("v270718"), "270718")
    }

    func testGrokKeepsLegacyIdentityAndSupportsBothApps() throws {
        let provider = ProviderKind.cursor
        XCTAssertEqual(provider.title, "Grok")
        XCTAssertEqual(provider.company, "xAI")
        XCTAssertEqual(provider.iconResource, "grok")
        XCTAssertEqual(provider.rawValue, "cursor")
        XCTAssertEqual(try JSONDecoder().decode(ProviderKind.self, from: Data(#""cursor""#.utf8)), provider)
        XCTAssertTrue(provider.applicationPaths.contains("/Applications/Grok Build.app/Contents/MacOS/Cursor"))
        XCTAssertTrue(provider.applicationPaths.contains("/Applications/Cursor.app/Contents/MacOS/Cursor"))
        XCTAssertTrue(provider.applicationPaths.contains("/Applications/Grok Bot.app/Contents/MacOS/Grok Bot"))
        XCTAssertTrue(provider.desktopBundleIdentifiers.contains("com.todesktop.230313mzl4w4u92"))
        XCTAssertTrue(provider.desktopBundleIdentifiers.contains("com.anysphere.sand"))
        XCTAssertNotNil(Bundle.main.url(forResource: "grok", withExtension: "png", subdirectory: "AgentIcons")
            ?? Bundle.main.url(forResource: "grok", withExtension: "png"))
    }

    @MainActor
    func testAllAgentIconsRenderAtExactRetinaPixels() throws {
        for provider in ProviderKind.allCases {
            let normal = try XCTUnwrap(AgentIconRenderer.cgImage(for: provider, size: 38, scale: 2.0, dimmed: false))
            XCTAssertEqual(normal.width, 76)
            XCTAssertEqual(normal.height, 76)
            let dimmed = try XCTUnwrap(AgentIconRenderer.cgImage(for: provider, size: 38, scale: 2.0, dimmed: true))
            XCTAssertEqual(dimmed.width, 76)
            XCTAssertEqual(dimmed.height, 76)
        }
    }

    func testGrokSafeStorageDecryptsTokenAndRespectsBackgroundPolicy() async throws {
        let password = Data("mock-safe-storage-secret".utf8)
        let key = try XCTUnwrap(GrokSafeStorage.deriveKey(from: password))
        let plaintextJWT = "header.payload.signature"
        let encrypted = try encryptSafeStorageToken(plaintextJWT, key: key)

        let storage = GrokSafeStorage(service: "Cursor Safe Storage", accounts: ["Cursor Key", "Cursor"]) { account, allowInteraction in
            if account == "Cursor Key" { return .missing }
            if account == "Cursor" { return allowInteraction ? .found(password) : .authorizationRequired }
            return .missing
        }

        let client = GrokQuotaClient(
            buildStorage: storage,
            readCandidates: { [.init(source: .grokBuild, rawAccessToken: encrypted, membershipType: "premium")] },
            load: { request in
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(plaintextJWT)")
                let url = try XCTUnwrap(request.url)
                let body: Data
                switch url.lastPathComponent {
                case "GetPlanInfo":
                    body = Data(#"{"isMerged":true,"planInfo":{"planName":"premium","includedUsagePeriod":"INCLUDED_USAGE_PERIOD_WEEKLY","includedUsageResetsAt":"1800604800000"}}"#.utf8)
                case "GetCurrentPeriodUsage":
                    XCTAssertEqual(request.httpBody, Data(#"{"personalScope":true}"#.utf8))
                    body = Data(#"{"billingCycleEnd":"1800604800000","planUsage":{"totalPercentUsed":24.5}}"#.utf8)
                case "GetUserPrepaidBilling":
                    body = Data(#"{"billingMode":"PREPAID_BILLING_MODE_PREPAID","eligible":true,"availableCents":"1446","fundedCents":"2000"}"#.utf8)
                case "GetSandUsageStatus":
                    body = Data(#"{"usagePercent":24.5,"isUnified":true}"#.utf8)
                default:
                    XCTFail("Unexpected endpoint \(url)")
                    body = Data("{}".utf8)
                }
                return (body, try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
            }
        )

        do {
            _ = try await client.fetch(manual: false)
            XCTFail("Background refresh must not prompt Keychain")
        } catch UsageReadError.unavailable {}

        let usage = try await client.fetch(manual: true)
        XCTAssertEqual(usage.provider, .cursor)
        XCTAssertEqual(usage.subscriptionTier, "premium")
        XCTAssertEqual(usage.sevenDay?.remaining ?? -1, 75.5, accuracy: 0.001)
        XCTAssertEqual(usage.sevenDay?.resetsAt?.timeIntervalSince1970, 1_800_604_800)
        XCTAssertEqual(usage.grokPrepaidUSD ?? -1, 14.46, accuracy: 0.001)
        XCTAssertEqual(usage.api?.remaining ?? -1, 72.3, accuracy: 0.001)

        // Subsequent background refresh uses the cached derived AES key in memory.
        let cachedUsage = try await client.fetch(manual: false)
        XCTAssertEqual(cachedUsage.sevenDay?.remaining ?? -1, 75.5, accuracy: 0.001)
    }

    func testGrokSQLiteReadsPlainAndUTF16LEBlobValues() throws {
        let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("state.vscdb")

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "CREATE TABLE ItemTable (key TEXT UNIQUE ON CONFLICT REPLACE, value BLOB);", nil, nil, nil), SQLITE_OK)

        let tokenUTF16 = try XCTUnwrap("\"eyJ.test.jwt\"".data(using: .utf16LittleEndian))
        let insertSQL = "INSERT INTO ItemTable (key, value) VALUES (?, ?);"
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, insertSQL, -1, &stmt, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, "cursorAuth/accessToken", -1, transient)
        _ = tokenUTF16.withUnsafeBytes { bytes in
            sqlite3_bind_blob(stmt, 2, bytes.baseAddress, Int32(tokenUTF16.count), transient)
        }
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
        sqlite3_reset(stmt)
        sqlite3_bind_text(stmt, 1, "cursorAuth/stripeMembershipType", -1, transient)
        sqlite3_bind_text(stmt, 2, "free", -1, transient)
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)

        let values = try GrokQuotaClient.readItemTableValues(
            at: dbURL,
            keys: ["cursorAuth/accessToken", "cursorAuth/stripeMembershipType"]
        )
        XCTAssertEqual(values["cursorAuth/accessToken"], "eyJ.test.jwt")
        XCTAssertEqual(values["cursorAuth/stripeMembershipType"], "free")
    }

    func testGrokQuotaParsesLegacySplitSinglePoolAndFreePlans() throws {
        let split = try GrokQuotaClient.parseUsage(
            planInfoData: Data(#"{"isMerged":false}"#.utf8),
            periodData: Data(#"{"billingCycleEnd":1800000000000,"planUsage":{"autoPercentUsed":12.5,"apiPercentUsed":40}}"#.utf8),
            dbMembershipType: "ultra"
        )
        XCTAssertEqual(split.cursorAutoComposer?.remaining ?? -1, 87.5, accuracy: 0.001)
        XCTAssertEqual(split.cursorAPI?.remaining ?? -1, 60, accuracy: 0.001)
        XCTAssertNil(split.sevenDay)

        let singlePool = try GrokQuotaClient.parseUsage(
            planInfoData: nil,
            periodData: Data(#"{"billingCycleEnd":1800000000000,"planUsage":{"autoPercentUsed":15}}"#.utf8),
            dbMembershipType: "express"
        )
        XCTAssertEqual(singlePool.cursorAutoComposer?.remaining ?? -1, 85, accuracy: 0.001)
        XCTAssertNil(singlePool.cursorAPI)

        let free = try GrokQuotaClient.parseUsage(
            planInfoData: Data(#"{"isMerged":false}"#.utf8),
            periodData: Data(#"{"billingCycleEnd":1800000000000,"planUsage":{"autoPercentUsed":5,"apiPercentUsed":0,"totalPercentUsed":2.5}}"#.utf8),
            dbMembershipType: "free"
        )
        XCTAssertNil(free.cursorAutoComposer)
        XCTAssertEqual(free.monthly?.remaining ?? -1, 97.5, accuracy: 0.001)
        XCTAssertEqual(free.subscriptionTier, "free")

        let legacyWithSeparateBot = try GrokQuotaClient.parseUsage(
            planInfoData: Data(#"{"isMerged":false}"#.utf8),
            periodData: Data(#"{"billingCycleEnd":1800000000000,"planUsage":{"autoPercentUsed":10,"apiPercentUsed":20}}"#.utf8),
            sandData: Data(#"{"usagePercent":35,"hasNonZeroIncludedLimit":true,"isUnified":false,"nextResetTimestampUtc":"2026-12-31T00:00:00Z"}"#.utf8),
            dbMembershipType: "pro"
        )
        XCTAssertEqual(legacyWithSeparateBot.grokBot?.remaining ?? -1, 65, accuracy: 0.001)
        XCTAssertNotNil(legacyWithSeparateBot.grokBot?.resetsAt)
    }

    func testGrokBotSecretsFallbackAndSandUnifiedUsage() async throws {
        let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let botPassword = Data("mock-bot-secret".utf8)
        let botKey = try XCTUnwrap(GrokSafeStorage.deriveKey(from: botPassword))
        let botJWT = "bot.header.payload.signature"
        let encryptedBotPayload = try encryptRawV10Base64(botJWT, key: botKey)

        let secretsURL = dir.appendingPathComponent("sand-secrets.json")
        let accountsJSON = try String(
            data: JSONSerialization.data(withJSONObject: [
                "active": "acct-1",
                "accounts": ["acct-1": ["cursor-access-token": encryptedBotPayload]]
            ]),
            encoding: .utf8
        )!
        try JSONSerialization.data(withJSONObject: ["version": 1, "cursor-accounts": accountsJSON]).write(to: secretsURL)

        let candidate = try XCTUnwrap(GrokQuotaClient.readBotAuthCandidate(at: secretsURL))
        XCTAssertEqual(candidate.source, .grokBot)

        let botStorage = GrokSafeStorage(service: "Grok Bot Safe Storage", accounts: ["Grok Bot Key"]) { account, _ in
            account == "Grok Bot Key" ? .found(botPassword) : .missing
        }

        let client = GrokQuotaClient(
            botStorage: botStorage,
            readCandidates: {
                [
                    .init(source: .grokBuild, rawAccessToken: "stale.build.jwt", membershipType: nil),
                    candidate
                ]
            },
            load: { request in
                let url = try XCTUnwrap(request.url)
                if request.value(forHTTPHeaderField: "Authorization") == "Bearer stale.build.jwt" {
                    return (Data(), try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil)))
                }
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(botJWT)")
                let body: Data
                switch url.lastPathComponent {
                case "GetPlanInfo":
                    body = Data(#"{"isMerged":false}"#.utf8)
                case "GetCurrentPeriodUsage":
                    body = Data(#"{}"#.utf8)
                case "GetSandUsageStatus":
                    body = Data(#"{"usagePercent":14,"isUnified":true,"grokPlanLabel":"Premium","nextResetTimestampUtc":"2026-12-31T00:00:00Z","prepaidAvailableCents":"850"}"#.utf8)
                default:
                    body = Data("{}".utf8)
                }
                return (body, try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
            }
        )

        let usage = try await client.fetch(manual: false)
        XCTAssertEqual(usage.sevenDay?.remaining ?? -1, 86, accuracy: 0.001)
        XCTAssertEqual(usage.subscriptionTier, "Premium")
        XCTAssertEqual(usage.grokPrepaidUSD ?? -1, 8.50, accuracy: 0.001)
    }

    private func encryptSafeStorageToken(_ plaintext: String, key: Data) throws -> String {
        "cursor-safe-storage:v1:" + (try encryptRawV10Base64(plaintext, key: key))
    }

    private func encryptRawV10Base64(_ plaintext: String, key: Data) throws -> String {
        let input = Data(plaintext.utf8)
        let iv = [UInt8](repeating: 0x20, count: kCCBlockSizeAES128)
        let capacity = input.count + kCCBlockSizeAES128
        var output = Data(count: capacity)
        var written = 0
        let status = output.withUnsafeMutableBytes { destination in
            key.withUnsafeBytes { keyBytes in
                input.withUnsafeBytes { source in
                    CCCrypt(
                        CCOperation(kCCEncrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionPKCS7Padding),
                        keyBytes.baseAddress,
                        key.count,
                        iv,
                        source.baseAddress,
                        input.count,
                        destination.baseAddress,
                        capacity,
                        &written
                    )
                }
            }
        }
        XCTAssertEqual(status, CCCryptorStatus(kCCSuccess))
        let payload = Data("v10".utf8) + output.prefix(written)
        return payload.base64EncodedString()
    }

}
