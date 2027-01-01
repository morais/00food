import Foundation
import Network
import Observation
import Security

struct FoodServiceError: LocalizedError {
    let message: String
    var status: Int? = nil
    var errorDescription: String? { message }

    static let signInRequired = Self(message: "Sign in again on your iPhone to resume syncing.", status: 401)
    static let sameAccountRequired = Self(message: "Use the Apple account you originally used with 00Food. Your saved changes are still on this iPhone.")
}

private struct ServerError: Decodable { var error: String }
private struct LoginResponse: Decodable {
    var token: String
    var tenant: Tenant
    struct Tenant: Decodable { var id: String; var email: String? }
}
private struct MeResponse: Decodable { var id: String? }
private struct FoodResponse: Decodable { var food: FoodItem }
private struct LogResponse: Decodable { var log: FoodLog }
private struct ProfileResponse: Decodable { var profile: FoodProfile }
private struct EstimationResponse: Decodable { var estimation: PendingEstimation }
private struct OKResponse: Decodable { var ok: Bool? }
private struct AcceptedResponse: Decodable { var foodId: String; var logId: String }
private struct DailyFeedbackResponse: Decodable { var request: DailyFeedbackRequest }
private struct PushRegistrationResponse: Decodable { var ok: Bool; var enabled: Bool }

struct MCPConnection: Decodable, Identifiable {
    var id: String
    var clientName: String
    var scopes: [String]
    var connectedAt: String
    var lastUsedAt: String?
    var expiresAt: String
    var activeEvents: [String]?
}
private struct ConnectionsResponse: Decodable { var connections: [MCPConnection] }

@MainActor @Observable final class FoodStore {
    var profile: FoodProfile?
    var foods: [FoodItem] = []
    var logs: [FoodLog] = []
    var estimations: [PendingEstimation] = []
    var dailyFeedback: [DailyFeedbackRequest] = []
    var dailyFeedbackEnabled = false
    private(set) var dailyReviewInstructions = ""
    private(set) var shareWorkoutDetailsWithAgent = false
    private(set) var shareSleepPeriodsWithAgent = false
    private(set) var dismissedDailyFeedbackCard: String?
    var connections: [MCPConnection] = []
    var hasLoadedConnections = false
    var accountEmail: String?
    var accountId: String?
    var startedAt: String?
    var busy = false
    var message: String?
    var syncError: String?
    var isOffline = false
    var isSyncing = false
    var hasLoadedSnapshot = false
    private(set) var token: String
    private(set) var needsSignIn = false
    private let baseURL: String
    private var operations: [OfflineFoodOperation] = []
    private var retryTask: Task<Void, Never>?
    /// The server's tag for the snapshot last applied, and the session it
    /// belongs to. Kept in memory only, so each launch starts with a full load.
    private var snapshotTag: (token: String, etag: String)?
    /// Launch and foreground fire several overlapping refresh triggers; a
    /// successful sync within this window satisfies the rest.
    private static let refreshInterval: TimeInterval = 30
    private var lastSnapshotAt: Date?
    private var lastConnectionsAt: Date?
    private var pathMonitorPrimed = false
    private let pathMonitor = NWPathMonitor()
    private static let tokenService = "00food.api-token"
    /// Sessions signed out while offline, revoked on the server once a connection returns.
    private static let pendingRevocationService = "00food.pending-revocations"

    init() {
        baseURL = (Bundle.main.object(forInfoDictionaryKey: "FoodServerBaseURL") as? String ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        token = Self.readToken()
        accountEmail = UserDefaults.standard.string(forKey: "accountEmail")
        if !token.isEmpty, let saved = try? OfflineFoodDisk.load(for: token) {
            apply(saved.snapshot)
            operations = saved.operations
            hasLoadedSnapshot = true
        }
        pathMonitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isOffline = path.status != .satisfied
                if path.status == .satisfied { await self.revokePendingSessions() }
                // The first callback reports the launch state; the app's own launch refresh covers it.
                defer { self.pathMonitorPrimed = true }
                guard self.pathMonitorPrimed else { return }
                if path.status == .satisfied && self.signedIn { try? await self.refresh(force: true) }
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "00food.network"))
    }

    var signedIn: Bool { !token.isEmpty }
    var pendingSyncCount: Int { operations.count }
    var mcpAddress: String { baseURL + "/mcp" }
    var accountStartedAt: Date? { FoodDates.parseTimestamp(startedAt) }
    var todaysLogs: [FoodLog] { logs(on: Date()) }
    var consumedToday: Int { todaysLogs.reduce(0) { $0 + $1.kcal } }
    var fruitVegToday: Int { min(5, todaysLogs.reduce(0) { $0 + $1.countedFruitVegPortions }) }
    var pendingDailyFeedbackCount: Int { dailyFeedback.filter { $0.state == "pending" }.count }
    var pendingAgentResponseKeys: [String] {
        let food = estimations.filter { $0.state == "pending" || $0.state == "uploading" }
            .map { "food:\($0.id):\($0.updatedAt)" }
        let days = dailyFeedback.filter { $0.state == "pending" }
            .map { "day:\($0.id):\($0.updatedAt)" }
        return (food + days).sorted()
    }
    var missingDailyFeedbackCount: Int { missingDailyFeedbackDates(includeHistory: true).count }
    var dailyFeedbackEnabledAt: String? {
        guard let accountId else { return nil }
        return UserDefaults.standard.string(forKey: "dailyFeedback.enabledAt.\(accountId)")
    }

    func dailyFeedbackCardIsDismissed(_ request: DailyFeedbackRequest) -> Bool {
        request.state == "ready" && request.feedback != nil &&
            dismissedDailyFeedbackCard == "\(request.id)|\(request.updatedAt)"
    }

    func dismissDailyFeedbackCard(_ request: DailyFeedbackRequest) {
        guard let accountId, request.state == "ready", request.feedback != nil else { return }
        // Only hide this received version; a new or revised review appears again.
        dismissedDailyFeedbackCard = "\(request.id)|\(request.updatedAt)"
        UserDefaults.standard.set(dismissedDailyFeedbackCard, forKey: "dailyFeedback.dismissedCard.\(accountId)")
    }

    func setDailyFeedbackEnabled(_ enabled: Bool) {
        guard let accountId else { return }
        dailyFeedbackEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "dailyFeedback.enabled.\(accountId)")
        if enabled {
            UserDefaults.standard.set(FoodDates.today(), forKey: "dailyFeedback.enabledAt.\(accountId)")
        }
    }

    func setDailyReviewInstructions(_ text: String) {
        guard let accountId else { return }
        dailyReviewInstructions = DailyReviewInstructions.limited(text)
        UserDefaults.standard.set(dailyReviewInstructions, forKey: "dailyFeedback.instructions.\(accountId)")
    }

    func setShareWorkoutDetailsWithAgent(_ enabled: Bool) {
        guard let accountId else { return }
        shareWorkoutDetailsWithAgent = enabled
        UserDefaults.standard.set(enabled, forKey: "dailyFeedback.shareWorkouts.\(accountId)")
    }

    func setShareSleepPeriodsWithAgent(_ enabled: Bool) {
        guard let accountId else { return }
        shareSleepPeriodsWithAgent = enabled
        UserDefaults.standard.set(enabled, forKey: "dailyFeedback.shareSleepPeriods.\(accountId)")
    }

    private var feedbackHealthSharing: DailyHealthSharing {
        DailyHealthSharing(reviewsEnabled: dailyFeedbackEnabled, shareWorkouts: shareWorkoutDetailsWithAgent,
                           shareSleep: shareSleepPeriodsWithAgent)
    }

    func requestDailyFeedback(_ upload: DailyFeedbackUpload) throws {
        if let existing = dailyFeedback.first(where: { $0.localDate == upload.localDate && $0.isMidday == (upload.kind == "midday") }) {
            guard upload.replacesRequestId == existing.id,
                  (existing.isMidday ? existing.state == "ready" : existing.canRequestNewReview(enabled: dailyFeedbackEnabled)) else { return }
        } else if upload.replacesRequestId != nil { return }
        var upload = upload
        upload.userInstructions = dailyReviewInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
        upload.healthDays = feedbackHealthSharing.filter(upload.healthDays)
        let now = Self.now()
        let request = DailyFeedbackRequest(id: upload.id, localDate: upload.localDate,
                                           state: "pending", feedback: nil,
                                           createdAt: now, updatedAt: now, kind: upload.kind, capturedAt: upload.capturedAt)
        try stage(.requestDailyFeedback(upload)) {
            dailyFeedback.removeAll { $0.localDate == upload.localDate && $0.isMidday == (upload.kind == "midday") }
            dailyFeedback.append(request)
            dailyFeedback.sort { $0.localDate > $1.localDate }
        }
    }

    func requestMissingDailyFeedback(using health: HealthEnergy, includeHistory: Bool,
                                    requireAccessibleHealth: Bool = false) async throws -> Int {
        let dates = missingDailyFeedbackDates(includeHistory: includeHistory)
        guard let first = dates.first, let last = dates.last else { return 0 }
        let calendar = Calendar.current
        let healthStart = calendar.date(byAdding: .day, value: -6, to: first) ?? first
        let accountToken = token
        let sharing = feedbackHealthSharing
        let healthHistory = try await health.dailyFeedbackHealth(from: healthStart, through: last,
                                                                includeWorkouts: sharing.includeWorkouts,
                                                                includeSleep: sharing.includeSleep,
                                                                requireAccessibleData: requireAccessibleHealth)
        try Task.checkCancellation()
        guard token == accountToken, includeHistory || dailyFeedbackEnabled else { return 0 }
        let timeZone = calendar.timeZone.identifier
        var queued = 0
        for date in dates {
            let key = FoodDates.localDate(for: date)
            let firstHealthDate = FoodDates.localDate(for:
                calendar.date(byAdding: .day, value: -6, to: date) ?? date)
            let healthDays = healthHistory.filter { $0.localDate >= firstHealthDate && $0.localDate <= key }
            let upload = DailyFeedbackUpload(id: UUID().uuidString.lowercased(), localDate: key,
                                             timeZone: timeZone, healthDays: healthDays)
            guard !dailyFeedback.contains(where: { !$0.isMidday && $0.localDate == key }) else { continue }
            try requestDailyFeedback(upload)
            queued += 1
        }
        return queued
    }

    func canRequestDailyFeedback(on date: Date) -> Bool {
        let key = FoodDates.localDate(for: date)
        return missingDailyFeedbackDates(includeHistory: true).contains {
            FoodDates.localDate(for: $0) == key
        }
    }

    func canRequestUpdatedDailyFeedback(on date: Date) -> Bool {
        signedIn && dailyFeedback.first { !$0.isMidday && $0.localDate == FoodDates.localDate(for: date) }?
            .canRequestNewReview(enabled: dailyFeedbackEnabled) == true
    }

    @discardableResult
    func requestDailyFeedback(on date: Date, using health: HealthEnergy, replaceExisting: Bool = false) async throws -> Bool {
        let eligible = replaceExisting ? canRequestUpdatedDailyFeedback(on: date) : canRequestDailyFeedback(on: date)
        guard eligible else { return false }
        let accountToken = token
        let calendar = Calendar.current
        let first = calendar.date(byAdding: .day, value: -6, to: date) ?? date
        let key = FoodDates.localDate(for: date)
        let previousID = replaceExisting ? dailyFeedback.first { !$0.isMidday && $0.localDate == key }?.id : nil
        let firstKey = FoodDates.localDate(for: first)
        let sharing = feedbackHealthSharing
        let healthDays = try await health.dailyFeedbackHealth(from: first, through: date,
            includeWorkouts: sharing.includeWorkouts, includeSleep: sharing.includeSleep)
            .filter { $0.localDate >= firstKey && $0.localDate <= key }
        guard token == accountToken,
              replaceExisting ? canRequestUpdatedDailyFeedback(on: date) : canRequestDailyFeedback(on: date) else { return false }
        if replaceExisting && dailyFeedback.first(where: { !$0.isMidday && $0.localDate == key })?.id != previousID { return false }
        try requestDailyFeedback(DailyFeedbackUpload(id: UUID().uuidString.lowercased(),
            localDate: key, timeZone: calendar.timeZone.identifier, healthDays: healthDays,
            replacesRequestId: previousID))
        return true
    }

    func requestMiddayFeedback(using health: HealthEnergy) async throws {
        guard let profile, signedIn else { return }
        let accountToken = token
        let previous = dailyFeedback.first { $0.isMidday && $0.localDate == FoodDates.today() }
        guard previous?.state != "pending" else { return }
        await health.refresh()
        let capturedAt = Date()
        let calendar = Calendar.current
        let first = calendar.date(byAdding: .day, value: -6, to: capturedAt) ?? capturedAt
        let sharing = feedbackHealthSharing
        let days = try await health.dailyFeedbackHealth(from: first, through: capturedAt,
            includeWorkouts: sharing.includeWorkouts, includeSleep: sharing.includeSleep, throughTime: capturedAt)
        guard token == accountToken else { return }
        let current = dailyFeedback.first { $0.isMidday && $0.localDate == FoodDates.localDate(for: capturedAt) }
        guard current?.id == previous?.id, current?.state != "pending" else { return }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        try requestDailyFeedback(DailyFeedbackUpload(id: UUID().uuidString.lowercased(),
            localDate: FoodDates.localDate(for: capturedAt, calendar: calendar), timeZone: calendar.timeZone.identifier,
            healthDays: days, replacesRequestId: previous?.id, kind: "midday",
            capturedAt: formatter.string(from: capturedAt),
            restingEstimateKcal: health.effectiveRestingKcal(for: profile)))
    }

    private func missingDailyFeedbackDates(includeHistory: Bool) -> [Date] {
        guard signedIn, hasLoadedSnapshot else { return [] }
        if !includeHistory && !dailyFeedbackEnabled { return [] }
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        guard let firstCompleted = calendar.date(byAdding: .day, value: -1, to: today),
              let accountStart = accountStartedAt.map({ calendar.startOfDay(for: $0) }) else { return [] }
        let dayLimit = includeHistory ? 90 : 7
        guard let limitStart = calendar.date(byAdding: .day, value: -dayLimit, to: today) else { return [] }
        // October 3 was cleared as a test day; October 4 is this app's first real day.
        let firstRealDay = FoodDates.parseLocalDate("2026-10-04") ?? accountStart
        var earliest = max(max(accountStart, limitStart), firstRealDay)
        if !includeHistory {
            guard let enabledAt = dailyFeedbackEnabledAt.flatMap(FoodDates.parseLocalDate),
                  let firstEnabledDay = calendar.date(byAdding: .day, value: -1, to: enabledAt) else { return [] }
            earliest = max(earliest, firstEnabledDay)
        }
        guard earliest <= firstCompleted else { return [] }
        let count = (calendar.dateComponents([.day], from: earliest, to: firstCompleted).day ?? 0) + 1
        let existing = Set(dailyFeedback.filter { !$0.isMidday }.map(\.localDate))
        return (0..<count).compactMap { offset in
            guard let day = calendar.date(byAdding: .day, value: offset, to: earliest),
                  !existing.contains(FoodDates.localDate(for: day)) else { return nil }
            return day
        }
    }
    func logs(on date: Date) -> [FoodLog] {
        let day = FoodDates.localDate(for: date)
        return logs.filter { $0.localDate == day }.sorted { $0.loggedAt > $1.loggedAt }
    }
    var foodsByUsage: [FoodItem] {
        FoodUsageRanking.rank(foods, logs: logs)
    }

    func signIn(identityToken: String, code: String, nonce: String) async throws {
        let previousToken = token
        let response: LoginResponse = try await call("/v1/auth/apple", method: "POST", body: [
            "identityToken": identityToken, "authorizationCode": code, "nonce": nonce,
        ], authenticated: false)
        do {
            guard token == previousToken else {
                throw FoodServiceError(message: "The 00Food account changed. Please try again.")
            }
            if previousToken.isEmpty {
                try Self.saveToken(response.token)
            } else {
                guard needsSignIn, accountId == nil || accountId == response.tenant.id else {
                    throw FoodServiceError.sameAccountRequired
                }
                while isSyncing { try await Task.sleep(for: .milliseconds(100)) }
                guard token == previousToken else {
                    throw FoodServiceError(message: "The 00Food account changed. Please try again.")
                }
                try OfflineFoodDisk.renewSession(from: previousToken, to: response.token,
                                                 accountId: response.tenant.id, saveToken: Self.saveToken)
            }
        } catch {
            Self.queueRevocation(of: response.token)
            Task { await revokePendingSessions() }
            throw error
        }
        token = response.token
        needsSignIn = false
        syncError = nil
        lastSnapshotAt = nil
        lastConnectionsAt = nil
        snapshotTag = nil
        accountEmail = response.tenant.email
        accountId = response.tenant.id
        UserDefaults.standard.set(accountEmail, forKey: "accountEmail")
        if previousToken.isEmpty {
            apply(FoodSnapshot(startedAt: nil, profile: nil, foods: [], logs: [], estimations: []))
            try await refresh(force: true)
        } else {
            Task { try? await refresh(force: true) }
        }
    }

    /// Syncs queued changes and reloads the snapshot. Without `force`, a call
    /// within `refreshInterval` of the last successful load is skipped unless
    /// local changes are waiting to sync.
    func refresh(force: Bool = false, quiet: Bool = false) async throws {
        guard signedIn, !needsSignIn, !isSyncing else { return }
        if !force, operations.isEmpty, let last = lastSnapshotAt,
           Date().timeIntervalSince(last) < Self.refreshInterval { return }
        isSyncing = true
        defer { isSyncing = false }
        do {
            while true {
                while let operation = operations.first {
                    try Task.checkCancellation()
                    try await replay(operation)
                    operations.removeFirst()
                    try persist()
                }
                let fetched = try await fetchSnapshot()
                try Task.checkCancellation()
                if !operations.isEmpty { continue }
                if accountId == nil {
                    let me: MeResponse = try await call("/v1/me")
                    accountId = me.id
                }
                // nil means 304: everything shown already matches the server.
                if let snapshot = fetched.snapshot {
                    apply(snapshot)
                    hasLoadedSnapshot = true
                    try persist()
                }
                snapshotTag = fetched.etag.map { (token, $0) }
                lastSnapshotAt = Date()
                syncError = nil
                isOffline = false
                retryTask?.cancel()
                retryTask = nil
                return
            }
        } catch {
            if Task.isCancelled || needsSignIn { return }
            if Self.isConnectionError(error) {
                if !quiet { isOffline = true }
                scheduleRetry()
            }
            else if !quiet { syncError = error.localizedDescription }
        }
    }

    // A staged operation may already have started a sync. Background work must
    // wait for that sync before iOS suspends the app, so the MCP event is sent.
    func refreshAndWait(quiet: Bool = false) async throws {
        while isSyncing { try await Task.sleep(for: .milliseconds(100)) }
        try Task.checkCancellation()
        let previousCheck = lastSnapshotAt
        try await refresh(force: true, quiet: quiet)
        try Task.checkCancellation()
        if needsSignIn { throw FoodServiceError.signInRequired }
        if lastSnapshotAt == previousCheck || isOffline || syncError != nil || pendingSyncCount > 0 {
            throw FoodServiceError(message: "Daily feedback is waiting for a successful sync")
        }
    }

    func registerPushDevice(installationId: String, deviceToken: String, environment: String) async throws {
        let _: PushRegistrationResponse = try await call("/v1/push/device", method: "PUT", body: [
            "installationId": installationId, "deviceToken": deviceToken, "environment": environment,
        ])
    }

    func saveProfile(_ input: FoodProfile) async throws {
        var local = input
        local.updatedAt = Self.now()
        try stage(.saveProfile(local)) { profile = local }
    }

    func createFood(name: String, serving: String, kcal: Int,
                    fruitVegPortions: Int = 0, source: String = "manual") async throws -> FoodItem {
        let now = Self.now()
        let food = FoodItem(id: UUID().uuidString.lowercased(), name: name, serving: serving,
                            kcal: kcal, source: source, useCount: 0, lastUsedAt: nil,
                            dismissedAt: nil, createdAt: now, updatedAt: now,
                            fruitVegPortions: fruitVegPortions)
        try stage(.createFood(food)) { foods.insert(food, at: 0) }
        return food
    }

    func log(_ food: FoodItem, quantity: Double = 1, id: String = UUID().uuidString.lowercased(),
             loggedAt: Date = Date(), localDate: String? = nil) async throws {
        guard !logs.contains(where: { $0.id == id }) else { return }
        let log = FoodLog(id: id, foodId: food.id,
                          foodName: food.name, serving: food.serving, quantity: quantity,
                          kcal: max(1, Int((Double(food.kcal) * quantity).rounded())),
                          localDate: localDate ?? FoodDates.localDate(for: loggedAt),
                          loggedAt: ISO8601DateFormatter().string(from: loggedAt),
                          fruitVegPortions: min(5, Int((Double(food.countedFruitVegPortions) * quantity).rounded())),
                          createdAt: Self.now())
        try stage(.log(log)) {
            logs.insert(log, at: 0)
            for index in dailyFeedback.indices where dailyFeedback[index].localDate == log.localDate {
                dailyFeedback[index].needsRefresh = true
            }
            if let index = foods.firstIndex(where: { $0.id == food.id }) {
                foods[index].useCount += 1
                foods[index].lastUsedAt = log.loggedAt
                foods[index].dismissedAt = nil
            }
        }
        message = "Logged \(food.name)"
    }

    func dismissFromFrequent(_ food: FoodItem) async throws {
        try stage(.dismissFood(food.id)) {
            if let index = foods.firstIndex(where: { $0.id == food.id }) { foods[index].dismissedAt = Self.now() }
        }
    }

    func setFruitVegPortions(_ portions: Int, for food: FoodItem) throws {
        guard (0...5).contains(portions) else { throw FoodServiceError(message: "Choose 0–5 portions") }
        try stage(.setFruitVegPortions(food.id, portions)) {
            if let index = foods.firstIndex(where: { $0.id == food.id }) {
                foods[index].fruitVegPortions = portions
                foods[index].updatedAt = Self.now()
            }
            for index in logs.indices where logs[index].foodId == food.id {
                logs[index].fruitVegPortions = min(5, Int((Double(portions) * logs[index].quantity).rounded()))
            }
        }
    }

    func moveLog(id: String, to date: Date) throws {
        guard let index = logs.firstIndex(where: { $0.id == id }) else {
            throw FoodServiceError(message: "This food is no longer in the log")
        }
        let day = logs[index].localDate
        let timeZone = TimeZone.current
        var calendar = Calendar.current
        calendar.timeZone = timeZone
        guard FoodDates.localDate(for: date, calendar: calendar) == day else {
            throw FoodServiceError(message: "Choose a time on the food’s logged day")
        }
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = timeZone
        let localTimestamp = formatter.string(from: date)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        let timestamp = formatter.string(from: date)
        guard FoodDates.parseTimestamp(logs[index].loggedAt) != FoodDates.parseTimestamp(timestamp) else { return }
        try stage(.moveLog(id, localTimestamp)) {
            logs[index].createdAt = logs[index].createdAt ?? logs[index].loggedAt
            logs[index].loggedAt = timestamp
            for index in dailyFeedback.indices where !dailyFeedback[index].isMidday && dailyFeedback[index].localDate == day {
                dailyFeedback[index].needsRefresh = true
            }
        }
    }

    func deleteLog(_ log: FoodLog) async throws {
        try stage(.deleteLog(log.id)) {
            logs.removeAll { $0.id == log.id }
            if let index = foods.firstIndex(where: { $0.id == log.foodId }) {
                foods[index].useCount = max(0, foods[index].useCount - 1)
            }
        }
    }

    func requestEstimate(description: String, photo: Data?, id: String = UUID().uuidString.lowercased(),
                         localDate: String? = nil, loggedAt: Date = Date()) async throws {
        guard !estimations.contains(where: { $0.id == id }) else { return }
        let now = Self.now()
        let estimation = PendingEstimation(id: id, description: description,
                                           hasPhoto: photo != nil, state: "uploading", proposedName: nil,
                                           proposedServing: nil, proposedKcal: nil, agentNote: nil,
                                           localDate: localDate ?? FoodDates.localDate(for: loggedAt),
                                           createdAt: now, updatedAt: now,
                                           loggedAt: ISO8601DateFormatter().string(from: loggedAt))
        try stage(.estimate(estimation, photo)) { estimations.insert(estimation, at: 0) }
    }

    func updateProposal(id: String, name: String, serving: String, kcal: Int,
                        fruitVegPortions: Int) async throws {
        let _: EstimationResponse = try await call("/v1/estimations/\(id)/proposal", method: "PUT", body: [
            "name": name, "serving": serving, "kcal": kcal, "fruitVegPortions": fruitVegPortions,
            "note": "Adjusted after review",
        ] as [String: Any])
    }

    func clarifyEstimate(id: String, text: String) throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...1000).contains(trimmed.utf16.count) else {
            throw FoodServiceError(message: "Clarification must be between 1 and 1,000 characters")
        }
        guard let index = estimations.firstIndex(where: { $0.id == id }) else {
            throw FoodServiceError(message: "This estimate is no longer open")
        }
        let clarificationId = UUID().uuidString.lowercased()
        try stage(.clarifyEstimate(id, clarificationId, trimmed)) {
            estimations[index].clarification = trimmed
            if estimations[index].state != "uploading" { estimations[index].state = "pending" }
            estimations[index].updatedAt = Self.now()
        }
    }

    func accept(_ estimation: PendingEstimation, matchingProposal: Bool = false) async throws {
        guard let loggedAt = estimation.mealTimestamp else {
            throw FoodServiceError(message: "The original meal time could not be read")
        }
        var body = [
            "loggedAt": ISO8601DateFormatter().string(from: loggedAt),
        ]
        if matchingProposal {
            guard estimations.first(where: { $0.id == estimation.id }) == estimation else {
                throw FoodServiceError(message: "This estimate changed. Ask for the latest estimate before approving it.")
            }
            body["expectedUpdatedAt"] = estimation.updatedAt
        }
        let _: AcceptedResponse = try await call("/v1/estimations/\(estimation.id)/accept", method: "POST", body: body)
        try await refresh(force: true)
    }

    func deleteEstimation(_ estimation: PendingEstimation) async throws {
        try stage(.deleteEstimate(estimation.id)) { estimations.removeAll { $0.id == estimation.id } }
    }

    func refreshConnections(force: Bool = false) async throws {
        if !force, let last = lastConnectionsAt, Date().timeIntervalSince(last) < Self.refreshInterval { return }
        let response: ConnectionsResponse = try await call("/v1/account/mcp-connections")
        connections = response.connections
        hasLoadedConnections = true
        lastConnectionsAt = Date()
    }

    func revokeConnection(_ connection: MCPConnection) async throws {
        let _: OKResponse = try await call("/v1/account/mcp-connections/\(connection.id)", method: "DELETE")
        connections.removeAll { $0.id == connection.id }
    }

    func signOut() async throws {
        guard !isSyncing else {
            throw FoodServiceError(message: "Sync is finishing. Try signing out again in a moment.")
        }
        guard operations.isEmpty else {
            if needsSignIn { throw FoodServiceError.signInRequired }
            throw FoodServiceError(message: "\(operations.count) change(s) are waiting to sync. Connect to the internet before signing out so they are not lost.")
        }
        let session = token
        if !needsSignIn {
            do {
                let _: OKResponse = try await call("/v1/auth/logout", method: "POST", bearer: session)
            } catch let error as FoodServiceError where error.status == 401 {
                // The server already considers this session ended.
            } catch {
                Self.queueRevocation(of: session)
            }
        }
        guard session == token, operations.isEmpty else {
            throw FoodServiceError(message: "Your account or saved changes were updated. Try signing out again after syncing.")
        }
        try OfflineFoodDisk.clear(for: session)
        Self.deleteToken()
        if let accountId { Self.forgetAccountDefaults(accountId) }
        token = ""
        needsSignIn = false
        accountEmail = nil
        accountId = nil
        startedAt = nil
        UserDefaults.standard.removeObject(forKey: "accountEmail")
        profile = nil
        foods = []
        logs = []
        estimations = []
        dailyFeedback = []
        dailyReviewInstructions = ""
        shareWorkoutDetailsWithAgent = false
        shareSleepPeriodsWithAgent = false
        dismissedDailyFeedbackCard = nil
        connections = []
        hasLoadedConnections = false
        syncError = nil
        hasLoadedSnapshot = false
        lastSnapshotAt = nil
        lastConnectionsAt = nil
    }

    func deleteAccount(identityToken: String, code: String, nonce: String) async throws {
        guard !isSyncing else {
            throw FoodServiceError(message: "Sync is finishing. Try deleting the account again in a moment.")
        }
        let _: OKResponse = try await call("/v1/auth/delete-account", method: "POST", body: [
            "identityToken": identityToken, "authorizationCode": code, "nonce": nonce,
        ])
        try OfflineFoodDisk.clear(for: token)
        Self.deleteToken()
        if let accountId { Self.forgetAccountDefaults(accountId) }
        token = ""
        needsSignIn = false
        accountEmail = nil
        accountId = nil
        startedAt = nil
        UserDefaults.standard.removeObject(forKey: "accountEmail")
        profile = nil
        foods = []
        logs = []
        estimations = []
        dailyFeedback = []
        dailyReviewInstructions = ""
        shareWorkoutDetailsWithAgent = false
        shareSleepPeriodsWithAgent = false
        dismissedDailyFeedbackCard = nil
        connections = []
        hasLoadedConnections = false
        operations = []
        syncError = nil
        hasLoadedSnapshot = false
        lastSnapshotAt = nil
        lastConnectionsAt = nil
    }

    /// Settings and Health export bookkeeping are stored per account in
    /// UserDefaults, which is backed up; none of it should outlive the session.
    private static func forgetAccountDefaults(_ accountId: String) {
        for key in ["dailyFeedback.enabled.\(accountId)", "dailyFeedback.enabledAt.\(accountId)",
                    "dailyFeedback.dismissedCard.\(accountId)", "dailyFeedback.instructions.\(accountId)",
                    "dailyFeedback.shareWorkouts.\(accountId)", "dailyFeedback.shareSleep.\(accountId)",
                    "dailyFeedback.shareSleepPeriods.\(accountId)"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        HealthEnergy.forgetDietaryExport(for: accountId)
    }

    private static func now() -> String {
        ISO8601DateFormatter().string(from: Date())
    }

    private static func isConnectionError(_ error: Error) -> Bool {
        error is URLError || (error as NSError).domain == NSURLErrorDomain
    }

    private func snapshot() -> FoodSnapshot {
        FoodSnapshot(accountId: accountId, startedAt: startedAt, profile: profile,
                     foods: foods, logs: logs, estimations: estimations,
                     dailyFeedback: dailyFeedback.filter { !$0.isMidday },
                     middayFeedback: dailyFeedback.filter(\.isMidday))
    }

    private func apply(_ snapshot: FoodSnapshot) {
        startedAt = snapshot.startedAt
        if let id = snapshot.accountId { accountId = id }
        profile = snapshot.profile
        foods = snapshot.foods
        logs = snapshot.logs
        estimations = snapshot.estimations
        dailyFeedback = (snapshot.dailyFeedback ?? []) + (snapshot.middayFeedback ?? [])
        dailyFeedbackEnabled = accountId.map { UserDefaults.standard.bool(forKey: "dailyFeedback.enabled.\($0)") } ?? false
        shareWorkoutDetailsWithAgent = accountId.map {
            UserDefaults.standard.bool(forKey: "dailyFeedback.shareWorkouts.\($0)")
        } ?? false
        // The earlier setting covered daily totals only.
        shareSleepPeriodsWithAgent = accountId.map {
            UserDefaults.standard.bool(forKey: "dailyFeedback.shareSleepPeriods.\($0)")
        } ?? false
        dailyReviewInstructions = DailyReviewInstructions.limited(accountId.flatMap {
            UserDefaults.standard.string(forKey: "dailyFeedback.instructions.\($0)")
        } ?? "")
        dismissedDailyFeedbackCard = accountId.flatMap {
            UserDefaults.standard.string(forKey: "dailyFeedback.dismissedCard.\($0)")
        }
    }

    private func persist() throws {
        try OfflineFoodDisk.save(OfflineFoodState(snapshot: snapshot(), operations: operations), for: token)
    }

    private func scheduleRetry() {
        guard retryTask == nil, !operations.isEmpty else { return }
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled, let self else { return }
            self.retryTask = nil
            try? await self.refresh()
        }
    }

    private func stage(_ operation: OfflineFoodOperation, update: () -> Void) throws {
        guard signedIn else { throw FoodServiceError(message: "Sign in before logging food") }
        let previous = snapshot()
        operations.append(operation)
        update()
        do { try persist() }
        catch {
            operations.removeLast()
            apply(previous)
            throw FoodServiceError(message: "Could not save this change on your iPhone: \(error.localizedDescription)")
        }
        Task { try? await refresh() }
    }

    private func replay(_ operation: OfflineFoodOperation) async throws {
        switch operation {
        case .saveProfile(let profile):
            let _: ProfileResponse = try await call("/v1/profile", method: "PUT", body: [
                "heightCm": profile.heightCm, "weightKg": profile.weightKg,
                "estimateProfile": profile.estimateProfile, "deficitPercent": profile.deficitPercent,
            ])
        case .createFood(let food):
            let _: FoodResponse = try await call("/v1/foods", method: "POST", body: [
                "id": food.id, "name": food.name, "serving": food.serving,
                "kcal": food.kcal, "fruitVegPortions": food.countedFruitVegPortions,
                "source": food.source,
            ])
        case .log(let log):
            let _: LogResponse = try await call("/v1/logs", method: "POST", body: [
                "id": log.id, "foodId": log.foodId, "quantity": log.quantity,
                "localDate": log.localDate, "loggedAt": log.loggedAt,
                "createdAt": log.createdAt ?? log.loggedAt,
            ])
        case .dismissFood(let id):
            let _: FoodResponse = try await call("/v1/foods/\(id)/dismiss", method: "POST")
        case .setFruitVegPortions(let id, let portions):
            let _: FoodResponse = try await call("/v1/foods/\(id)/fruit-veg-portions", method: "PUT",
                                                 body: ["fruitVegPortions": portions])
        case .moveLog(let id, let timestamp):
            do {
                let _: OKResponse = try await call("/v1/logs/\(id)/time", method: "PUT", body: ["loggedAt": timestamp])
            } catch let error as FoodServiceError where error.status == 404 && error.message == "Log not found" { break }
        case .deleteLog(let id):
            do { let _: OKResponse = try await call("/v1/logs/\(id)", method: "DELETE") }
            catch let error as FoodServiceError where error.status == 404 { break }
        case .estimate(let estimation, let photo):
            guard let loggedAt = estimation.mealTimestamp else {
                throw FoodServiceError(message: "The original meal time could not be read")
            }
            // Multipart keeps the description and photo in one request without
            // base64 inflation, so the agent sees both together.
            let form = Self.multipartForm(fields: ["id": estimation.id, "description": estimation.description,
                                                   "localDate": estimation.localDate,
                                                   "loggedAt": ISO8601DateFormatter().string(from: loggedAt)],
                                          jpeg: photo)
            let _: EstimationResponse = try await call("/v1/estimations", method: "POST", raw: form)
        case .clarifyEstimate(let estimationId, let clarificationId, let text):
            do {
                let _: EstimationResponse = try await call("/v1/estimations/\(estimationId)/clarifications",
                                                           method: "POST", body: ["id": clarificationId, "text": text])
            } catch let error as FoodServiceError where error.status == 404 {
                // The estimate can be approved or discarded elsewhere before an offline clarification syncs.
                estimations.removeAll { $0.id == estimationId }
            }
        case .deleteEstimate(let id):
            do { let _: OKResponse = try await call("/v1/estimations/\(id)", method: "DELETE") }
            catch let error as FoodServiceError where error.status == 404 { break }
        case .requestDailyFeedback(let upload):
            // Recheck sharing at transmission time: opting out also covers
            // reviews that were queued while offline before the setting changed.
            let permittedDays = feedbackHealthSharing.filter(upload.healthDays)
            let healthDays = permittedDays.map { day -> [String: Any] in
                var fields: [String: Any] = ["localDate": day.localDate,
                 "activeKcal": day.activeKcal as Any? ?? NSNull(),
                 "restingKcal": day.restingKcal as Any? ?? NSNull(),
                 "waterMl": day.waterMl as Any? ?? NSNull(),
                 "weightKg": day.weightKg as Any? ?? NSNull(),
                 "bodyFatPercent": day.bodyFatPercent as Any? ?? NSNull()]
                if let workouts = day.workouts {
                    fields["workouts"] = workouts.map { workout -> [String: Any] in
                        ["id": workout.id, "activity": workout.activity,
                         "startedAt": workout.startedAt, "endedAt": workout.endedAt,
                         "durationMinutes": workout.durationMinutes,
                         "activeKcal": workout.activeKcal as Any? ?? NSNull(),
                         "distanceMeters": workout.distanceMeters as Any? ?? NSNull()]
                    }
                    fields["workoutsTruncated"] = day.workoutsTruncated ?? false
                }
                if let sleepMinutes = day.sleepMinutes { fields["sleepMinutes"] = sleepMinutes }
                if let periods = day.sleepPeriods {
                    fields["sleepPeriods"] = periods.map { ["startedAt": $0.startedAt, "endedAt": $0.endedAt] }
                    fields["sleepPeriodsTruncated"] = day.sleepPeriodsTruncated ?? false
                }
                if let night = day.nightlySleep {
                    fields["nightlySleep"] = ["startedAt": night.startedAt, "endedAt": night.endedAt,
                        "awakeMinutes": night.awakeMinutes as Any? ?? NSNull(),
                        "interruptionCount": night.interruptionCount as Any? ?? NSNull(),
                        "remMinutes": night.remMinutes as Any? ?? NSNull(),
                        "coreMinutes": night.coreMinutes as Any? ?? NSNull(),
                        "deepMinutes": night.deepMinutes as Any? ?? NSNull(),
                        "unclassifiedMinutes": night.unclassifiedMinutes as Any? ?? NSNull()]
                }
                return fields
            }
            var body: [String: Any] = [
                "id": upload.id, "localDate": upload.localDate,
                "timeZone": upload.timeZone, "healthDays": healthDays,
            ]
            if let previousID = upload.replacesRequestId { body["replacesRequestId"] = previousID }
            if let units = upload.displayUnits { body["displayUnits"] = units }
            if let instructions = upload.userInstructions { body["userInstructions"] = instructions }
            if let kind = upload.kind { body["kind"] = kind }
            if let capturedAt = upload.capturedAt { body["capturedAt"] = capturedAt }
            if let resting = upload.restingEstimateKcal { body["restingEstimateKcal"] = resting }
            let _: DailyFeedbackResponse = try await call("/v1/daily-feedback", method: "POST", body: body)
        }
    }

    /// Retries the server-side logout for sessions that ended while offline, so
    /// a signed-out token does not stay valid until it expires.
    func revokePendingSessions() async {
        for pending in Self.pendingRevocations() {
            do {
                let _: OKResponse = try await call("/v1/auth/logout", method: "POST", bearer: pending)
            } catch let error as FoodServiceError where error.status == 401 {
                // Already invalid on the server.
            } catch {
                continue
            }
            Self.removePendingRevocation(pending)
        }
    }

    /// Loads /v1/snapshot, revalidating with the last tag when the local copy
    /// came from the server unchanged. Returns a nil snapshot on 304.
    private func fetchSnapshot() async throws -> (snapshot: FoodSnapshot?, etag: String?) {
        guard let url = URL(string: baseURL + "/v1/snapshot"), url.scheme == "https" || url.host == "localhost" else {
            throw FoodServiceError(message: "Server address is missing")
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        let session = try activeSessionToken()
        request.setValue("Bearer \(session)", forHTTPHeaderField: "Authorization")
        let tag = snapshotTag?.token == session && hasLoadedSnapshot ? snapshotTag?.etag : nil
        if let tag { request.setValue(tag, forHTTPHeaderField: "If-None-Match") }
        let (data, response) = try await URLSession.shared.data(for: request)
        let etag = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "ETag")
        try check(response, data: data, session: session, allowsNotModified: tag != nil)
        if (response as? HTTPURLResponse)?.statusCode == 304 { return (nil, etag ?? tag) }
        return (try JSONDecoder().decode(FoodSnapshot.self, from: data), etag)
    }

    private func call<T: Decodable>(_ path: String, method: String = "GET", body: [String: Any]? = nil,
                                     raw: (body: Data, contentType: String)? = nil,
                                     authenticated: Bool = true, bearer: String? = nil) async throws -> T {
        guard let url = URL(string: baseURL + path), url.scheme == "https" || url.host == "localhost" else {
            throw FoodServiceError(message: "Server address is missing")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        let session = authenticated && bearer == nil ? try activeSessionToken() : nil
        if let credential = bearer ?? session { request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        } else if let raw {
            request.setValue(raw.contentType, forHTTPHeaderField: "Content-Type")
            request.httpBody = raw.body
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        try check(response, data: data, session: session)
        return try JSONDecoder().decode(T.self, from: data)
    }

    static func multipartForm(fields: [String: String], jpeg: Data?) -> (body: Data, contentType: String) {
        let boundary = "00food-\(UUID().uuidString)"
        var body = Data()
        func append(_ text: String) { body.append(Data(text.utf8)) }
        for (name, value) in fields.sorted(by: { $0.key < $1.key }) {
            append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n")
        }
        if let jpeg {
            append("--\(boundary)\r\nContent-Disposition: form-data; name=\"photo\"; filename=\"photo.jpg\"\r\n")
            append("Content-Type: image/jpeg\r\n\r\n")
            body.append(jpeg)
            append("\r\n")
        }
        append("--\(boundary)--\r\n")
        return (body, "multipart/form-data; boundary=\(boundary)")
    }

    private func activeSessionToken() throws -> String {
        guard signedIn, !needsSignIn else { throw FoodServiceError.signInRequired }
        return token
    }

    private func check(_ response: URLResponse, data: Data, session: String?, allowsNotModified: Bool = false) throws {
        if let session, session != token {
            throw FoodServiceError(message: "The 00Food session changed. Please try again.")
        }
        guard let http = response as? HTTPURLResponse else { throw FoodServiceError(message: "No server response") }
        if http.statusCode == 401, session != nil {
            needsSignIn = true
            syncError = nil
            retryTask?.cancel()
            retryTask = nil
            throw FoodServiceError.signInRequired
        }
        if allowsNotModified, http.statusCode == 304 { return }
        guard (200..<300).contains(http.statusCode) else {
            let detail = (try? JSONDecoder().decode(ServerError.self, from: data).error) ?? "Server error (\(http.statusCode))"
            throw FoodServiceError(message: detail, status: http.statusCode)
        }
    }

    private static func readToken() -> String { readKeychain(tokenService) }

    private static func saveToken(_ token: String) throws {
        guard writeKeychain(tokenService, token) else {
            throw FoodServiceError(message: "Could not save the sign-in session")
        }
    }

    private static func deleteToken() { deleteKeychain(tokenService) }

    private static func pendingRevocations() -> [String] {
        readKeychain(pendingRevocationService).split(separator: "\n").map(String.init)
    }

    private static func queueRevocation(of token: String) {
        guard !token.isEmpty else { return }
        let tokens = pendingRevocations().filter { $0 != token } + [token]
        _ = writeKeychain(pendingRevocationService, tokens.suffix(10).joined(separator: "\n"))
    }

    private static func removePendingRevocation(_ token: String) {
        let tokens = pendingRevocations().filter { $0 != token }
        if tokens.isEmpty { deleteKeychain(pendingRevocationService) }
        else { _ = writeKeychain(pendingRevocationService, tokens.joined(separator: "\n")) }
    }

    private static func readKeychain(_ service: String) -> String {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecReturnData as String: true,
                                    kSecMatchLimit as String: kSecMatchLimitOne]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    private static func writeKeychain(_ service: String, _ value: String) -> Bool {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service]
        let attributes: [String: Any] = [kSecValueData as String: Data(value.utf8),
                                         kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            return SecItemAdd(query.merging(attributes) { _, value in value } as CFDictionary, nil) == errSecSuccess
        }
        return status == errSecSuccess
    }

    private static func deleteKeychain(_ service: String) {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service]
        SecItemDelete(query as CFDictionary)
    }
}
