import Foundation
import SwiftUI
import AppKit
import UserNotifications
import ServiceManagement

private final class AppModelObserverStore: @unchecked Sendable {
    var appActivation: NSObjectProtocol?
    var quitRequest: NSObjectProtocol?

    deinit {
        if let appActivation {
            NSWorkspace.shared.notificationCenter.removeObserver(appActivation)
        }
        if let quitRequest {
            NotificationCenter.default.removeObserver(quitRequest)
        }
    }
}

private struct DeviceNotificationClient: Sendable {
    func requestAuthorization() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
    }

    @discardableResult
    func scheduleReset(identifier: String, title: String, body: String, at date: Date, silent: Bool = false) async -> Bool {
        guard date > Date() else { return false }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = silent ? nil : .default
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, date.timeIntervalSinceNow), repeats: false)
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)
        do {
            try await UNUserNotificationCenter.current().add(request)
            return true
        } catch {
            return false
        }
    }

    func notifyNow(identifier: String, title: String, body: String, silent: Bool = false) async {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = silent ? nil : .default
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        try? await UNUserNotificationCenter.current().add(request)
    }

    func cancel(identifiers: [String]) {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: identifiers)
    }

    func cancelResetNotifications(identifierPrefixes: [String]) async {
        guard !identifierPrefixes.isEmpty else { return }
        let center = UNUserNotificationCenter.current()
        let identifiers = await center.pendingNotificationRequests()
            .map(\.identifier)
            .filter { identifier in identifierPrefixes.contains { identifier.hasPrefix($0) } }
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
        await clearDelivered(identifierPrefixes: identifierPrefixes)
    }

    func clearDelivered(identifierPrefixes: [String]) async {
        guard !identifierPrefixes.isEmpty else { return }
        let center = UNUserNotificationCenter.current()
        let deliveredIdentifiers = await center.deliveredNotifications()
            .map(\.request.identifier)
            .filter { identifier in identifierPrefixes.contains { identifier.hasPrefix($0) } }
        center.removeDeliveredNotifications(withIdentifiers: deliveredIdentifiers)
    }

}

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var statuses: [AgentStatus] = []
    @Published private(set) var lastUpdated: Date?
    @Published private(set) var isRefreshing = false
    @Published private(set) var activeProvider: ProviderKind?
    @Published var deviceNotificationsEnabled = false
    @Published private(set) var enabledProviders: [ProviderKind: Bool]
    @Published var launchAtLoginEnabled = false
    @Published private(set) var launchAtLoginRequiresApproval = false
    @Published var message = "准备就绪"
    @Published private(set) var providerOrder: [ProviderKind]
    @Published private(set) var appVersion = AppUpdateChecker.currentVersion

    private let detector = AgentDetector()
    private let deviceNotifications = DeviceNotificationClient()
    private var autoRefreshTask: Task<Void, Never>?
    private var refreshPending = false
    private var manualRefreshPending = false
    private let observerStore = AppModelObserverStore()

    private static let deviceNotificationsKey = "deviceNotificationsEnabled"
    private static let providerEnabledKeyPrefix = "providerEnabled."
    private static let lowQuotaStateKeyPrefix = "lowQuotaState."
    private static let lastActiveProviderKey = "lastActiveProvider"
    private static let menuUsageCacheKey = "menuUsageCache"
    private static let menuAPICacheKey = "menuAPICache"
    private static let cursorMeterKey = "cursorActiveMeter"
    private static let antigravityCreditsActiveKey = "antigravityCreditsActive"

    init() {
        let defaults = UserDefaults.standard
        providerOrder = Self.loadProviderOrder()
        enabledProviders = Dictionary(uniqueKeysWithValues: ProviderKind.allCases.map { provider in
            let key = Self.providerEnabledKeyPrefix + provider.rawValue
            return (provider, defaults.object(forKey: key) as? Bool ?? true)
        })
        deviceNotificationsEnabled = UserDefaults.standard.bool(forKey: Self.deviceNotificationsKey)
        launchAtLoginEnabled = SMAppService.mainApp.status == .enabled
        launchAtLoginRequiresApproval = SMAppService.mainApp.status == .requiresApproval
        let rememberedProvider = defaults.string(forKey: Self.lastActiveProviderKey).flatMap(ProviderKind.init(rawValue:))
        if let frontmost = NSWorkspace.shared.frontmostApplication {
            let provider = provider(for: frontmost)
            activeProvider = provider ?? rememberedProvider.flatMap { providerEnabled($0) ? $0 : nil }
            if let provider { defaults.set(provider.rawValue, forKey: Self.lastActiveProviderKey) }
        } else {
            activeProvider = rememberedProvider.flatMap { providerEnabled($0) ? $0 : nil }
        }
        observerStore.appActivation = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            Task { @MainActor [weak self] in
                let provider = self?.provider(for: app)
                if let provider {
                    self?.activeProvider = provider
                    UserDefaults.standard.set(provider.rawValue, forKey: Self.lastActiveProviderKey)
                }
            }
        }
        observerStore.quitRequest = NotificationCenter.default.addObserver(
            forName: .quitResetRequested,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.quitApplication() }
        }
        autoRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: .seconds(60))
            }
        }
        // Retire only Reset!'s own hook, leaving unrelated Grok configuration alone.
        try? RetiredIntegrationCleanup.removeGrokHook()
        defaults.removeObject(forKey: "buildIntegration.grokBuild.enabled")
        // The notification center is authoritative, including requests from older builds.
        defaults.removeObject(forKey: "pendingResetEvents")
        defaults.removeObject(forKey: "scheduledDeviceResetNotifications")
        Task {
            await deviceNotifications.cancelResetNotifications(identifierPrefixes: ["reset.Kimi.", "reset.Antigravity."])
        }
        UserDefaults.standard.removeObject(forKey: "usageHistory.v1")
        _ = SparkleUpdateController.shared
    }

    deinit {
        autoRefreshTask?.cancel()
    }

    func quitApplication() {
        autoRefreshTask?.cancel()
        NSApplication.shared.terminate(nil)
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            message = "无法更新开机自启：\(error.localizedDescription)"
        }
        launchAtLoginEnabled = SMAppService.mainApp.status == .enabled
        launchAtLoginRequiresApproval = SMAppService.mainApp.status == .requiresApproval
        if launchAtLoginRequiresApproval {
            message = "请在系统设置的登录项中允许 Reset!"
        }
    }

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    func providerEnabled(_ provider: ProviderKind) -> Bool {
        enabledProviders[provider] ?? true
    }

    func setProvider(_ provider: ProviderKind, enabled: Bool) {
        enabledProviders[provider] = enabled
        UserDefaults.standard.set(enabled, forKey: Self.providerEnabledKeyPrefix + provider.rawValue)
        if !enabled {
            statuses.removeAll { $0.provider == provider }
            if activeProvider == provider { activeProvider = visibleStatuses.first?.provider }
            Task {
                await deviceNotifications.cancelResetNotifications(
                    identifierPrefixes: ["reset.\(provider.title)."]
                )
            }
        }
        Task { await refresh() }
    }

    var menuUsageFraction: Double {
        guard let activeProvider else { return 0 }
        if let usage = statuses.first(where: { $0.provider == activeProvider })?.usage {
            return menuFraction(for: usage)
        }
        guard statuses.isEmpty, activeProvider != .googleAntigravity else { return 0 }
        let cache = UserDefaults.standard.dictionary(forKey: Self.menuUsageCacheKey) as? [String: Double]
        return max(0, min(1, cache?[activeProvider.rawValue] ?? 0))
    }

    var menuUsageIsKnown: Bool {
        guard let activeProvider else { return false }
        if statuses.first(where: { $0.provider == activeProvider })?.usage != nil { return true }
        guard statuses.isEmpty, activeProvider != .googleAntigravity else { return false }
        let cache = UserDefaults.standard.dictionary(forKey: Self.menuUsageCacheKey) as? [String: Double]
        return cache?[activeProvider.rawValue] != nil
    }

    var menuUsageUsesAPI: Bool {
        guard let activeProvider else { return false }
        if let usage = statuses.first(where: { $0.provider == activeProvider })?.usage {
            return isUsingAPI(usage)
        }
        guard statuses.isEmpty, activeProvider != .googleAntigravity else { return false }
        let cache = UserDefaults.standard.dictionary(forKey: Self.menuAPICacheKey) as? [String: Bool]
        return cache?[activeProvider.rawValue] ?? false
    }

    private func menuFraction(for usage: ProviderUsage) -> Double {
        if isUsingAPI(usage), let api = usage.api {
            return max(0, min(1, api.remaining / 100))
        }
        if usage.provider == .googleAntigravity, isUsingAPI(usage) {
            return 1
        }
        if usage.provider == .cursor, usage.cursorAutoComposer != nil || usage.cursorAPI != nil {
            let cursorWindow = UserDefaults.standard.string(forKey: Self.cursorMeterKey) == "api"
                ? (usage.cursorAPI ?? usage.cursorAutoComposer)
                : (usage.cursorAutoComposer ?? usage.cursorAPI)
            return max(0, min(1, (cursorWindow?.remaining ?? 0) / 100))
        }
        let window: QuotaWindow?
        if usage.groups.isEmpty {
            if let weekly = usage.sevenDay, weekly.remaining <= 20 {
                window = weekly
            } else {
                window = usage.fiveHour ?? usage.monthly ?? usage.sevenDay
            }
        } else {
            let weekly = usage.groups.compactMap(\.sevenDay).min(by: { $0.remaining < $1.remaining })
            if let weekly, weekly.remaining <= 20 {
                window = weekly
            } else {
                window = usage.groups.compactMap(\.fiveHour).min(by: { $0.remaining < $1.remaining })
                    ?? weekly
            }
        }
        return max(0, min(1, (window?.remaining ?? 0) / 100))
    }

    private func updateMenuUsageCache() {
        var cache = UserDefaults.standard.dictionary(forKey: Self.menuUsageCacheKey) as? [String: Double] ?? [:]
        var apiCache = UserDefaults.standard.dictionary(forKey: Self.menuAPICacheKey) as? [String: Bool] ?? [:]
        for status in statuses {
            guard let usage = status.usage else { continue }
            cache[status.provider.rawValue] = menuFraction(for: usage)
            apiCache[status.provider.rawValue] = isUsingAPI(usage)
        }
        UserDefaults.standard.set(cache, forKey: Self.menuUsageCacheKey)
        UserDefaults.standard.set(apiCache, forKey: Self.menuAPICacheKey)
    }

    private func isUsingAPI(_ usage: ProviderUsage) -> Bool {
        if usage.provider == .cursor, usage.cursorAutoComposer != nil || usage.cursorAPI != nil {
            return UserDefaults.standard.string(forKey: Self.cursorMeterKey) == "api"
        }
        if usage.provider == .googleAntigravity {
            let hasExhaustedPool = usage.groups.contains {
                ($0.fiveHour?.remaining ?? 0) <= 0 && ($0.sevenDay?.remaining ?? 0) <= 0
            }
            return hasExhaustedPool && usage.displayableAICredits != nil && (usage.apiActive == true
                || UserDefaults.standard.bool(forKey: Self.antigravityCreditsActiveKey))
        }
        let includedUnavailable = (usage.fiveHour?.remaining ?? 0) <= 0
            && (usage.sevenDay?.remaining ?? usage.monthly?.remaining ?? 0) <= 0
        return includedUnavailable && (usage.api?.utilization ?? 0) > 0
    }

    private func provider(for app: NSRunningApplication) -> ProviderKind? {
        let identity = [app.localizedName, app.bundleIdentifier]
            .compactMap { $0?.lowercased() }
            .joined(separator: " ")
        return ProviderKind.allCases.first { provider in
            providerEnabled(provider)
                && ([provider.title] + provider.executableNames + provider.desktopBundleIdentifiers)
                .map { $0.lowercased() }
                .contains { identity.contains($0) }
        }
    }

    var visibleStatuses: [AgentStatus] {
        providerOrder
            .filter { providerEnabled($0) }
            .compactMap { provider in statuses.first(where: { $0.provider == provider }) }
    }

    private static let defaultProviderOrder: [ProviderKind] = [.chatGPT, .googleAntigravity, .claudeCode, .cursor]
    private static let orderKey = "providerOrder"
    private static let activityScoresKey = "providerActivityScores"

    private static func loadProviderOrder() -> [ProviderKind] {
        guard let raw = UserDefaults.standard.array(forKey: orderKey) as? [String] else { return defaultProviderOrder }
        let decoded = raw.compactMap(ProviderKind.init(rawValue:))
        return defaultProviderOrder.filter { !decoded.contains($0) } + decoded
    }

    private func saveProviderOrder() {
        UserDefaults.standard.set(providerOrder.map(\.rawValue), forKey: Self.orderKey)
    }

    func refresh(manual: Bool = false) async {
        guard !isRefreshing else {
            refreshPending = true
            manualRefreshPending = manualRefreshPending || manual
            return
        }
        isRefreshing = true
        message = "正在更新额度…"
        let previousStatuses = statuses
        let providers = ProviderKind.allCases.filter { providerEnabled($0) }
        statuses = await detector.detect(providers: providers, manual: manual).filter { providerEnabled($0.provider) }
        statuses = statuses.map { status in
            var enriched = status
            let previous = previousStatuses.first { $0.provider == status.provider }
            enriched.diagnostics = Self.diagnostics(for: status, previous: previous)
            return enriched
        }
        await reconcileResetNotifications()
        await notifyLowQuotaTransitions(previous: previousStatuses, current: statuses)
        await notifySessionQuotaTransitions(previous: previousStatuses, current: statuses)
        updateCursorMeterSelection(previous: previousStatuses, current: statuses)
        updateAntigravityCreditsSelection(previous: previousStatuses, current: statuses)
        updateMenuUsageCache()
        updateAutomaticProviderOrder()
        lastUpdated = Date()
        isRefreshing = false
        message = statuses.isEmpty ? "没有发现 Agent" : "已更新额度状态"
        if refreshPending {
            let manual = manualRefreshPending
            refreshPending = false
            manualRefreshPending = false
            await refresh(manual: manual)
        }
    }

    nonisolated private static func diagnostics(for status: AgentStatus, previous: AgentStatus?) -> ProviderDiagnostics {
        let prior = previous?.diagnostics
        if status.state == .notInstalled || status.state == .installed {
            return ProviderDiagnostics(
                health: .healthy,
                lastSuccessfulRead: nil,
                consecutiveFailures: 0,
                message: status.detail,
                source: status.executable ?? "本机探测",
                failureStartedAt: nil
            )
        }
        guard status.state == .connected else {
            let failures = (prior?.consecutiveFailures ?? 0) + 1
            let failureStartedAt = prior?.failureStartedAt ?? Date()
            let isSustainedFailure = Date().timeIntervalSince(failureStartedAt) >= 10 * 60
            let health: ProviderHealth
            if status.state == .needsLogin || status.state == .needsSubscription || status.state == .tokenStale {
                health = isSustainedFailure ? .authorizationRequired : .stale
            } else {
                health = isSustainedFailure ? .failing : .stale
            }
            return ProviderDiagnostics(
                health: health,
                lastSuccessfulRead: prior?.lastSuccessfulRead,
                consecutiveFailures: failures,
                message: status.detail,
                source: status.executable ?? "本机探测",
                failureStartedAt: failureStartedAt
            )
        }
        return ProviderDiagnostics(
            health: .healthy,
            lastSuccessfulRead: Date(),
            consecutiveFailures: 0,
            message: nil,
            source: status.executable ?? "Provider API",
            failureStartedAt: nil
        )
    }

    func openAgent(_ provider: ProviderKind) {
        let paths: [String]
        switch provider {
        case .chatGPT: paths = ["/Applications/ChatGPT.app"]
        case .cursor:
            if let url = provider.desktopBundleIdentifiers.compactMap({
                NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0)
            }).first {
                NSWorkspace.shared.open(url)
                return
            }
            paths = ["/Applications/Grok Build.app", "/Applications/Cursor.app", "/Applications/Grok Bot.app"]
        case .googleAntigravity:
            paths = ["/Applications/Gemini.app", "/Applications/Antigravity.app", "/Applications/Antigravity IDE.app"]
            if let url = provider.desktopBundleIdentifiers.compactMap({
                NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0)
            }).first {
                NSWorkspace.shared.open(url)
                return
            }
        case .claudeCode:
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.anthropic.claudefordesktop") {
                NSWorkspace.shared.open(url)
                return
            }
            paths = ["/Applications/Claude.app", "/System/Applications/Utilities/Terminal.app"]
        }
        guard let path = paths.first(where: { FileManager.default.fileExists(atPath: $0) }) else {
            message = "未找到 \(provider.title) 的可打开应用"
            return
        }
        let url = URL(fileURLWithPath: path)
        NSWorkspace.shared.open(url)
    }

    private func updateCursorMeterSelection(previous: [AgentStatus], current: [AgentStatus]) {
        guard let old = previous.first(where: { $0.provider == .cursor })?.usage,
              let new = current.first(where: { $0.provider == .cursor })?.usage else { return }
        let autoDelta = (new.cursorAutoComposer?.utilization ?? 0) - (old.cursorAutoComposer?.utilization ?? 0)
        let apiDelta = (new.cursorAPI?.utilization ?? 0) - (old.cursorAPI?.utilization ?? 0)
        if apiDelta > 0.001 || autoDelta > 0.001 {
            UserDefaults.standard.set(apiDelta > autoDelta ? "api" : "auto", forKey: Self.cursorMeterKey)
        }
    }

    private func updateAntigravityCreditsSelection(previous: [AgentStatus], current: [AgentStatus]) {
        guard let index = statuses.firstIndex(where: { $0.provider == .googleAntigravity }),
              var new = statuses[index].usage else { return }
        let hasExhaustedPool = new.groups.contains {
            ($0.fiveHour?.remaining ?? 0) <= 0 && ($0.sevenDay?.remaining ?? 0) <= 0
        }
        guard hasExhaustedPool, new.displayableAICredits != nil else {
            UserDefaults.standard.set(false, forKey: Self.antigravityCreditsActiveKey)
            new.apiActive = false
            statuses[index].usage = new
            return
        }
        let oldUsage = previous.first(where: { $0.provider == .googleAntigravity })?.usage
        if let oldCredits = oldUsage?.aiCredits, let newCredits = new.aiCredits, newCredits < oldCredits {
            UserDefaults.standard.set(true, forKey: Self.antigravityCreditsActiveKey)
        }
        new.apiActive = UserDefaults.standard.bool(forKey: Self.antigravityCreditsActiveKey)
            || oldUsage?.apiActive == true
        statuses[index].usage = new
    }

    private func updateAutomaticProviderOrder() {
        var scores = UserDefaults.standard.dictionary(forKey: Self.activityScoresKey) as? [String: Double] ?? [:]
        let runningApps = NSWorkspace.shared.runningApplications
        let frontmost = NSWorkspace.shared.frontmostApplication

        for provider in ProviderKind.allCases {
            let names = ([provider.title] + provider.executableNames).map { $0.lowercased() }
            let isRunning = runningApps.contains { app in
                let identity = [app.localizedName, app.bundleIdentifier]
                    .compactMap { $0?.lowercased() }
                    .joined(separator: " ")
                return names.contains { identity.contains($0) }
            }
            guard isRunning else { continue }
            let frontmostIdentity = [frontmost?.localizedName, frontmost?.bundleIdentifier]
                .compactMap { $0?.lowercased() }
                .joined(separator: " ")
            let isFrontmost = names.contains { frontmostIdentity.contains($0) }
            scores[provider.rawValue, default: 0] += isFrontmost ? 5 : 1
        }

        let previousRank = Dictionary(uniqueKeysWithValues: providerOrder.enumerated().map { ($0.element, $0.offset) })
        providerOrder = ProviderKind.allCases.sorted { lhs, rhs in
            let lhsScore = scores[lhs.rawValue, default: 0]
            let rhsScore = scores[rhs.rawValue, default: 0]
            if lhsScore != rhsScore { return lhsScore > rhsScore }
            return previousRank[lhs, default: Int.max] < previousRank[rhs, default: Int.max]
        }
        UserDefaults.standard.set(scores, forKey: Self.activityScoresKey)
        saveProviderOrder()
    }

    func checkForUpdates(force: Bool = true) {
        SparkleUpdateController.shared.checkForUpdates()
    }

    func openRepository() {
        AppUpdateChecker.open(AppUpdateChecker.repositoryURL)
    }

    func setDeviceNotificationsEnabled(_ enabled: Bool) async {
        if enabled {
            let granted = await deviceNotifications.requestAuthorization()
            deviceNotificationsEnabled = granted
            message = granted ? "设备通知已启用" : "设备通知权限未开启"
        } else {
            deviceNotificationsEnabled = false
        }
        UserDefaults.standard.set(deviceNotificationsEnabled, forKey: Self.deviceNotificationsKey)
        if deviceNotificationsEnabled {
            await refresh()
        } else {
            await reconcileResetNotifications()
        }
    }

    private func notifySessionQuotaTransitions(previous: [AgentStatus], current: [AgentStatus]) async {
        guard deviceNotificationsEnabled else { return }
        for status in current {
            guard let usage = status.usage, usage.isCached != true else { continue }
            let previousUsage = previous.first(where: { $0.provider == status.provider })?.usage
            func check(label: String, period: String, previousWindow: QuotaWindow?, currentWindow: QuotaWindow?) async {
                guard let currentWindow else { return }
                guard SessionQuotaNotificationLogic.shouldNotifyRestore(
                    previousRemaining: previousWindow?.remaining,
                    currentRemaining: currentWindow.remaining
                ) else { return }
                let dayBucket = Int(Date().timeIntervalSince1970 / 86_400)
                await deviceNotifications.notifyNow(
                    identifier: "reset.restored.\(status.provider.rawValue).\(label).\(period).\(dayBucket)",
                    title: "\(status.provider.title) 额度已重置",
                    body: "\(label)的\(period)已恢复。",
                    silent: false
                )
            }
            if usage.groups.isEmpty {
                await check(label: status.provider.title, period: "5 小时额度", previousWindow: previousUsage?.fiveHour, currentWindow: usage.fiveHour)
                await check(label: status.provider.title, period: "一周额度", previousWindow: previousUsage?.sevenDay, currentWindow: usage.sevenDay)
                await check(label: status.provider.title, period: "账单周期", previousWindow: previousUsage?.monthly, currentWindow: usage.monthly)
            } else {
                for group in usage.groups {
                    let previousGroup = previousUsage?.groups.first(where: { $0.name == group.name })
                    await check(label: group.name, period: "5 小时额度", previousWindow: previousGroup?.fiveHour, currentWindow: group.fiveHour)
                    await check(label: group.name, period: "一周额度", previousWindow: previousGroup?.sevenDay, currentWindow: group.sevenDay)
                }
            }
        }
    }

    private func notifyLowQuotaTransitions(previous: [AgentStatus], current: [AgentStatus]) async {
        for status in current where providerEnabled(status.provider) {
            guard let usage = status.usage, usage.isCached != true else { continue }
            let previousUsage = previous.first(where: { $0.provider == status.provider })?.usage
            var alerts: [(String, String, Double)] = []
            func collect(label: String, period: String, previous: QuotaWindow?, current: QuotaWindow?) {
                let key = Self.lowQuotaStateKeyPrefix
                    + "\(status.provider.rawValue).\(label).\(period)"
                let wasPersistedLow = UserDefaults.standard.bool(forKey: key)
                let remaining = current?.remaining
                let isLow = remaining.map { $0 <= QuotaWindow.criticalRemainingThreshold } ?? false
                let shouldNotify = previous != nil
                    ? LowQuotaNotificationLogic.shouldNotify(
                        previousRemaining: previous?.remaining,
                        currentRemaining: remaining
                    )
                    : (isLow && !wasPersistedLow)
                UserDefaults.standard.set(isLow, forKey: key)
                guard shouldNotify, let remaining else { return }
                alerts.append((label, period, remaining))
            }
            if usage.groups.isEmpty {
                collect(label: status.provider.title, period: "5 小时额度", previous: previousUsage?.fiveHour, current: usage.fiveHour)
                collect(label: status.provider.title, period: "一周额度", previous: previousUsage?.sevenDay, current: usage.sevenDay)
                collect(label: status.provider.title, period: "账单周期", previous: previousUsage?.monthly, current: usage.monthly)
                collect(label: status.provider.title, period: "API 额度", previous: previousUsage?.api, current: usage.api)
                collect(label: "Grok + Composer", period: "账单周期", previous: previousUsage?.cursorAutoComposer, current: usage.cursorAutoComposer)
                collect(label: "其他模型 API", period: "账单周期", previous: previousUsage?.cursorAPI, current: usage.cursorAPI)
                collect(label: "Grok Bot", period: "一周额度", previous: previousUsage?.grokBot, current: usage.grokBot)
            } else {
                for group in usage.groups {
                    let old = previousUsage?.groups.first(where: { $0.name == group.name })
                    collect(label: group.name, period: "5 小时额度", previous: old?.fiveHour, current: group.fiveHour)
                    collect(label: group.name, period: "一周额度", previous: old?.sevenDay, current: group.sevenDay)
                }
            }
            for (label, period, remaining) in alerts {
                let body = "\(label)的\(period)仅剩 \(Int(remaining))%。"
                if deviceNotificationsEnabled {
                    await deviceNotifications.notifyNow(
                        identifier: "reset.low.\(status.provider.rawValue).\(label).\(period).\(Int(Date().timeIntervalSince1970 / 3600))",
                        title: "\(status.provider.title) 额度偏低",
                        body: body
                    )
                }
            }
        }
    }

    private func reconcileResetNotifications() async {
        let pending = await UNUserNotificationCenter.current().pendingNotificationRequests()
        let enabled = deviceNotificationsEnabled ? Set(ProviderKind.allCases.filter(providerEnabled)) : []
        let plan = ResetReminderPlan(statuses: statuses, enabled: enabled, pending: Set(pending.map(\.identifier)))
        deviceNotifications.cancel(identifiers: plan.obsolete)
        for event in plan.toSchedule {
            guard deviceNotificationsEnabled, providerEnabled(event.provider) else { continue }
            await deviceNotifications.scheduleReset(
                identifier: event.id,
                title: "\(event.provider.title) 额度重置提醒",
                body: "\(event.quotaName)的\(event.periodName)预计此时重置。",
                at: event.resetAt
            )
            // Settings can change while Notification Center accepts the request.
            if !deviceNotificationsEnabled || !providerEnabled(event.provider) {
                deviceNotifications.cancel(identifiers: [event.id])
            }
        }
        await deviceNotifications.clearDelivered(identifierPrefixes: plan.recoveredPrefixes)
    }
}
