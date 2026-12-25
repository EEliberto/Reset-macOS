import Foundation
import SwiftUI

enum ProviderKind: String, CaseIterable, Codable, Identifiable, Hashable, Sendable {
    case claudeCode = "cc"
    case chatGPT = "chatgpt"
    // Keep the persisted IDs so existing preferences and quota caches survive renames.
    case cursor
    case googleAntigravity = "antigravity"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .claudeCode: "Claude"
        case .chatGPT: "ChatGPT"
        case .cursor: "Grok"
        case .googleAntigravity: "Gemini"
        }
    }

    var company: String {
        switch self {
        case .claudeCode: "Anthropic"
        case .chatGPT: "OpenAI"
        case .cursor: "xAI"
        case .googleAntigravity: "Google"
        }
    }

    var iconResource: String {
        switch self {
        case .claudeCode: "claude"
        case .chatGPT: "chatgpt"
        case .cursor: "grok"
        case .googleAntigravity: "gemini"
        }
    }

    var accent: Color {
        switch self {
        case .claudeCode: .orange
        case .chatGPT: .mint
        case .cursor: Color(red: 0.42, green: 0.48, blue: 0.56)
        case .googleAntigravity: .blue
        }
    }

    // Brand-derived colors from the bundled provider icons, kept subtle for quota UI.
    var accentGradient: [Color] {
        switch self {
        case .claudeCode:
            [Color(red: 1.0, green: 0.38, blue: 0.18), Color(red: 1.0, green: 0.62, blue: 0.18)]
        case .chatGPT:
            [Color(red: 0.18, green: 0.72, blue: 0.66), Color(red: 0.30, green: 0.82, blue: 0.72)]
        case .cursor:
            [Color(red: 0.30, green: 0.35, blue: 0.42), Color(red: 0.54, green: 0.60, blue: 0.68)]
        case .googleAntigravity:
            [Color(red: 0.18, green: 0.48, blue: 0.98), Color(red: 0.34, green: 0.74, blue: 1.0)]
        }
    }

    var executableNames: [String] {
        switch self {
        case .claudeCode: ["claude"]
        case .chatGPT: ["codex"]
        case .cursor: ["grok-build", "cursor-agent", "cursor"]
        case .googleAntigravity: ["agy", "agy-ide", "antigravity", "antigravity-cli"]
        }
    }

    var applicationPaths: [String] {
        switch self {
        case .claudeCode: ["/Applications/Claude.app/Contents/MacOS/Claude"]
        case .chatGPT: [
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli",
            "/Applications/ChatGPT.app/Contents/Resources/codex"
        ]
        case .cursor: [
            "/Applications/Grok Build.app/Contents/MacOS/Cursor",
            "/Applications/Grok Build.app/Contents/MacOS/Grok Build",
            "/Applications/Cursor.app/Contents/MacOS/Cursor",
            "/Applications/Grok Bot.app/Contents/MacOS/Grok Bot"
        ]
        case .googleAntigravity: [
            "/Applications/Gemini.app/Contents/MacOS/Gemini",
            "/Applications/Antigravity.app/Contents/MacOS/Antigravity",
            "/Applications/Antigravity.app/Contents/MacOS/antigravity",
            "/Applications/Antigravity IDE.app/Contents/MacOS/Antigravity IDE",
            "/Applications/Antigravity IDE.app/Contents/MacOS/Antigravity"
        ]
        }
    }

    /// Process markers include both CLI launches and the desktop app's worker processes.
    /// They intentionally do not depend on whether the app is frontmost.
    var activityProcessMarkers: [String] {
        switch self {
        case .chatGPT:
            // Desktop liveness is deliberately handled by com.openai.codex below.
            // Do not match ChatGPT Classic by its process name.
            ["/codex"]
        case .claudeCode:
            ["/.local/bin/claude", "/claude", "claude-code"]
        case .cursor:
            [
                "grok build.app/contents/macos/cursor",
                "grok build.app/contents/macos/grok build",
                "cursor.app/contents/macos/cursor",
                "grok bot.app/contents/macos/grok bot",
                "grok-build",
                "cursor-agent"
            ]
        case .googleAntigravity:
            [
                "gemini.app/contents/macos/gemini",
                "gemini.app/contents/helpers/agy",
                "antigravity.app/contents/macos/antigravity",
                "antigravity ide.app/contents/macos/antigravity",
                "antigravity-cli",
                "agy-ide",
                "/agentapi"
            ]
        }
    }

    var desktopBundleIdentifiers: [String] {
        switch self {
        case .chatGPT: ["com.openai.codex"]
        case .claudeCode: ["com.anthropic.claudefordesktop"]
        case .cursor: ["com.todesktop.230313mzl4w4u92", "com.anysphere.sand"]
        case .googleAntigravity: [
            "com.google.GeminiMacOS",
            "com.google.antigravity",
            "com.google.antigravity-ide",
            "com.google.antigravity.ide"
        ]
        }
    }

}


enum AgentState: String, Codable, Sendable {
    case connected
    case cached
    case installed
    case needsLogin
    case needsSubscription
    case tokenStale
    case unavailable
    case notInstalled

    var title: String {
        switch self {
        case .connected: "已连接"
        case .cached: "上次读取"
        case .installed: "已安装"
        case .needsLogin: "需要登录"
        case .needsSubscription: "需订阅"
        case .tokenStale: "令牌需刷新"
        case .unavailable: "暂不可用"
        case .notInstalled: "未安装"
        }
    }
}

enum AgentActivityState: String, Codable, Sendable {
    case running
    case waiting
    case completed
    case failed
    case opened
    case idle
    case unavailable

    var title: String {
        switch self {
        case .running: "正在执行"
        case .waiting: "等待你的操作"
        case .completed: "刚刚完成"
        case .failed: "任务失败"
        case .opened: "已打开"
        case .idle: "空闲"
        case .unavailable: "未运行"
        }
    }
}

struct AgentActivity: Codable, Equatable, Sendable {
    var state: AgentActivityState
    var processID: Int32?
    var command: String?
    var observedAt: Date
}

enum ProviderHealth: String, Codable, Sendable {
    case healthy
    case stale
    case failing
    case authorizationRequired

    var title: String {
        switch self {
        case .healthy: "数据正常"
        case .stale: "数据暂时不可用"
        case .failing: "持续读取失败"
        case .authorizationRequired: "需要重新授权"
        }
    }
}

struct ProviderDiagnostics: Codable, Equatable, Sendable {
    var health: ProviderHealth
    var lastSuccessfulRead: Date?
    var consecutiveFailures: Int
    var message: String?
    var source: String
    var failureStartedAt: Date? = nil
}

struct QuotaWindow: Codable, Equatable, Sendable {
    var utilization: Double
    var resetsAt: Date?
    var windowSeconds: Int

    /// Matches CodexBar session-quota depleted threshold.
    static let depletedRemainingThreshold: Double = 0.0001
    /// Only remind about resets when remaining is this low (or lower).
    static let criticalRemainingThreshold: Double = 20

    var remaining: Double { max(0, min(100, 100 - utilization)) }
    /// True when this window is actively consuming quota and has a known reset boundary.
    var hasActiveResetWindow: Bool { utilization > Self.depletedRemainingThreshold && resetsAt != nil }
    /// True when remaining is effectively zero (eligible for a one-shot restore notification).
    var isDepleted: Bool { remaining <= Self.depletedRemainingThreshold }
    /// True when remaining is low enough that a reset reminder is useful.
    var isCriticallyLow: Bool { remaining <= Self.criticalRemainingThreshold }
    var isSessionWindow: Bool { windowSeconds > 0 && windowSeconds <= 6 * 3600 }
    var isWeeklyOrLongerWindow: Bool { windowSeconds > 6 * 3600 }
}

enum SessionQuotaTransition: Equatable, Sendable {
    case none
    case depleted
    case restored
}

enum SessionQuotaNotificationLogic {
    static func transition(previousRemaining: Double?, currentRemaining: Double?) -> SessionQuotaTransition {
        guard let previousRemaining, let currentRemaining else { return .none }
        let wasDepleted = previousRemaining <= QuotaWindow.depletedRemainingThreshold
        let isDepleted = currentRemaining <= QuotaWindow.depletedRemainingThreshold
        if !wasDepleted, isDepleted { return .depleted }
        if wasDepleted, !isDepleted { return .restored }
        return .none
    }

    /// Schedule a restore reminder for 5h / weekly / monthly windows that are
    /// critically low (≤20% remaining), including fully depleted.
    static func shouldScheduleRestoreReminder(window: QuotaWindow?, now: Date = Date()) -> Bool {
        guard let window,
              window.windowSeconds > 0,
              window.isCriticallyLow,
              let resetAt = window.resetsAt,
              resetAt > now else { return false }
        return true
    }

    /// Live "额度已重置" alerts only when the prior sample was critically low.
    static func shouldNotifyRestore(previousRemaining: Double?, currentRemaining: Double?) -> Bool {
        guard let previousRemaining, let currentRemaining else { return false }
        return previousRemaining <= QuotaWindow.criticalRemainingThreshold
            && currentRemaining > QuotaWindow.criticalRemainingThreshold
    }
}

struct ProviderUsage: Codable, Equatable, Sendable {
    var provider: ProviderKind
    var fiveHour: QuotaWindow?
    var sevenDay: QuotaWindow?
    var monthly: QuotaWindow?
    var capturedAt: Date
    var groups: [QuotaGroup] = []
    var isCached: Bool? = nil
    var aiCredits: Double? = nil
    var subscriptionTier: String? = nil
    var api: QuotaWindow? = nil
    var apiActive: Bool? = nil
    var cursorAutoComposer: QuotaWindow? = nil
    var cursorAPI: QuotaWindow? = nil
    var grokPrepaidUSD: Double? = nil
    var grokBot: QuotaWindow? = nil
    var fiveHourPending: Bool? = nil

    func cachedSnapshot(now: Date) -> ProviderUsage? {
        guard capturedAt <= now else { return nil }
        func valid(_ window: QuotaWindow?) -> QuotaWindow? {
            guard let window, window.windowSeconds > 0 else { return nil }
            let end = capturedAt.addingTimeInterval(TimeInterval(window.windowSeconds))
            return now < min(end, window.resetsAt ?? end) ? window : nil
        }
        var copy = self
        copy.fiveHour = valid(fiveHour)
        copy.sevenDay = valid(sevenDay)
        copy.monthly = valid(monthly)
        copy.api = valid(api)
        if fiveHour != nil && copy.fiveHour == nil { copy.fiveHourPending = true }
        copy.groups = groups.compactMap { group in
            let five = valid(group.fiveHour)
            let weekly = valid(group.sevenDay)
            guard five != nil || weekly != nil else { return nil }
            return QuotaGroup(name: group.name, fiveHour: five, sevenDay: weekly,
                              fiveHourPending: group.fiveHour != nil && five == nil ? true : nil)
        }
        guard copy.fiveHour != nil || copy.sevenDay != nil || copy.monthly != nil || !copy.groups.isEmpty else { return nil }
        copy.isCached = true
        return copy
    }

    /// A zero balance represents unavailable credits, not a quota worth showing.
    var displayableAPIWindow: QuotaWindow? {
        guard let api, api.remaining > 0 else { return nil }
        return api
    }

    var displayableAICredits: Double? {
        guard let aiCredits, aiCredits > 0 else { return nil }
        return aiCredits
    }

    var displayableCursorAPIWindow: QuotaWindow? {
        guard let cursorAPI, cursorAPI.remaining > 0 else { return nil }
        return cursorAPI
    }

}

struct QuotaGroup: Identifiable, Codable, Equatable, Sendable {
    var name: String
    var fiveHour: QuotaWindow?
    var sevenDay: QuotaWindow?
    var fiveHourPending: Bool? = nil

    var id: String { name }
}

struct AgentStatus: Identifiable, Codable, Equatable, Sendable {
    var provider: ProviderKind
    var state: AgentState
    var executable: String?
    var usage: ProviderUsage?
    var detail: String?
    var activity: AgentActivity? = nil
    var diagnostics: ProviderDiagnostics? = nil

    var id: String { provider.rawValue }

}


enum LowQuotaNotificationLogic {
    static func shouldNotify(previousRemaining: Double?, currentRemaining: Double?) -> Bool {
        guard let currentRemaining,
              currentRemaining <= QuotaWindow.criticalRemainingThreshold else { return false }
        guard let previousRemaining else { return true }
        return previousRemaining > QuotaWindow.criticalRemainingThreshold
    }
}

struct ResetReminder: Equatable {
    let provider: ProviderKind
    let quotaName: String
    let periodName: String
    let resetAt: Date

    var id: String {
        // Keep the previous identifier format so installed reminders can be reconciled on upgrade.
        "reset.\(provider.title).\(quotaName).\(periodName).\(Int(resetAt.timeIntervalSince1970))"
    }
}

struct ResetReminderPlan {
    let obsolete: [String]
    let toSchedule: [ResetReminder]
    let recoveredPrefixes: [String]

    init(statuses: [AgentStatus], enabled: Set<ProviderKind>, pending: Set<String>, now: Date = Date()) {
        var managed = Set(ProviderKind.allCases).subtracting(enabled)
        var desired = [ResetReminder]()
        var recovered = [String]()
        for status in statuses where enabled.contains(status.provider) {
            // A cached reading or temporary outage cannot supersede a live deadline.
            if status.state == .cached || status.state == .unavailable || status.usage?.isCached == true { continue }
            managed.insert(status.provider)
            guard status.state == .connected, let usage = status.usage else { continue }

            func collect(_ window: QuotaWindow?, quota: String, period: String, eligible: Bool = true) {
                guard let window else { return }
                if !window.isCriticallyLow {
                    recovered.append("reset.\(status.provider.title).\(quota).\(period).")
                }
                guard eligible, SessionQuotaNotificationLogic.shouldScheduleRestoreReminder(window: window, now: now),
                      let date = window.resetsAt else { return }
                desired.append(ResetReminder(provider: status.provider, quotaName: quota, periodName: period, resetAt: date))
            }

            if usage.groups.isEmpty {
                let name = status.provider.title
                let longer = usage.sevenDay ?? usage.monthly
                collect(usage.fiveHour, quota: name, period: "5 小时额度", eligible: longer?.isDepleted != true)
                collect(usage.sevenDay, quota: name, period: "一周额度")
                collect(usage.monthly, quota: name, period: "账单周期")
                collect(usage.cursorAutoComposer, quota: "Grok + Composer", period: "账单周期")
                collect(usage.cursorAPI, quota: "其他模型 API", period: "账单周期")
                collect(usage.grokBot, quota: "Grok Bot", period: "一周额度")
            } else {
                for group in usage.groups {
                    collect(group.fiveHour, quota: group.name, period: "5 小时额度", eligible: group.sevenDay?.isDepleted != true)
                    collect(group.sevenDay, quota: group.name, period: "一周额度")
                }
            }
        }
        let prefixes = managed.map { "reset.\($0.title)." }
        let desiredIDs = Set(desired.map(\.id))
        obsolete = pending.subtracting(desiredIDs).filter { id in prefixes.contains(where: id.hasPrefix) }
        toSchedule = desired.filter { !pending.contains($0.id) }
        recoveredPrefixes = recovered
    }
}
