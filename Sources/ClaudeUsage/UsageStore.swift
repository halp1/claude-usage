import AppKit
import ClaudeUsageCore
import Observation
import ServiceManagement

/// Owns the polling loop and the last known good numbers for every account.
///
/// A failed fetch never clears an account's numbers: the panel keeps showing
/// its last real values and marks them stale, which is more useful than
/// blanking on a blip.
@MainActor
@Observable
final class UsageStore {
    /// One entry per signed-in account, in sign-in order.
    private(set) var accounts: [AccountState] = []
    /// Set when nothing could be listed at all, such as no accounts yet.
    private(set) var lastError: String?
    private(set) var isRefreshing = false

    /// Recomputed on every tick so countdowns stay live without extra fetches.
    private(set) var now = Date()

    struct AccountState: Identifiable, Equatable {
        let account: Account
        /// Last successful numbers, kept across failed fetches.
        var snapshot: UsageSnapshot?
        /// Why the latest fetch failed, if it did.
        var error: String?
        /// After a 429, no request for this account before this time.
        var coolingUntil: Date?

        var id: String { account.key }
        var title: String { account.email ?? "Claude account" }
        var isStale: Bool { error != nil && snapshot != nil }
    }

    /// What the menu bar shows: every account's numbers pooled together.
    var combined: UsageSnapshot? {
        UsageSnapshot.combined(accounts.compactMap(\.snapshot))
    }

    /// Recent readings per account, kept across launches.
    private(set) var history: [String: AccountHistory]
    private let historyFile: HistoryFile?

    /// One window's readings and where they are heading, for the panel.
    struct Trend {
        let samples: [UsageSample]
        let forecast: Forecast?
        let start: Date
        let end: Date
        /// Readings this short a slice of the window draw as a stray dash.
        let spansEnough: Bool

        init?(samples: [UsageSample], forecast: Forecast?, kind: LimitKind, resetsAt: Date?) {
            guard let first = samples.first else { return nil }
            let end = resetsAt ?? first.at.addingTimeInterval(kind.duration)
            let start = end.addingTimeInterval(-kind.duration)
            self.samples = samples.filter { $0.at >= start }
            self.start = start
            self.end = end
            self.forecast = forecast
            let kept = self.samples
            spansEnough = kept.count >= 2
                && kept[kept.count - 1].at.timeIntervalSince(kept[0].at) >= kind.minimumSpan
        }
    }

    func trend(for state: AccountState, _ kind: LimitKind) -> Trend? {
        guard let history = history[state.id]?[kind] else { return nil }
        return Trend(
            samples: history.samples,
            forecast: history.forecast(now: now),
            kind: kind,
            resetsAt: state.snapshot?.window(kind)?.resetsAt
        )
    }

    /// The pooled trend, matching `combined`.
    func combinedTrend(_ kind: LimitKind) -> Trend? {
        let listed = accounts.filter { $0.snapshot != nil }
        guard !listed.isEmpty else { return nil }
        if listed.count == 1 { return trend(for: listed[0], kind) }
        let windows = listed.map { $0.snapshot?.window(kind) }
        let histories = listed.map { history[$0.id]?[kind] }
        let members = zip(windows, histories).map { Forecast.Member(window: $0, history: $1, now: now) }
        return Trend(
            samples: UsageHistory.pooledSeries(zip(windows, histories).map { $0 == nil ? nil : $1 ?? UsageHistory(kind: kind) }),
            forecast: Forecast.pooled(members),
            kind: kind,
            resetsAt: combined?.window(kind)?.resetsAt
        )
    }

    /// When the pool runs out before it resets, if that is still ahead.
    func combinedRunsOut(_ kind: LimitKind) -> Date? {
        guard let date = combinedTrend(kind)?.forecast?.runsOutAt, date > now else { return nil }
        return date
    }

    var isStale: Bool { accounts.contains { $0.error != nil } && combined != nil }

    /// An error worth surfacing on the menu bar item.
    var headlineError: String? {
        lastError ?? accounts.first(where: { $0.error != nil }).map { "\($0.title): \($0.error ?? "")" }
    }

    let client: UsageClient
    private let interval: TimeInterval
    private var timer: Timer?

    init(client: UsageClient = UsageClient(), interval: TimeInterval = 120, historyFile: HistoryFile? = .standard) {
        self.client = client
        self.interval = interval
        self.historyFile = historyFile
        self.history = historyFile?.load() ?? [:]
    }

    /// Records only fresh readings: a kept snapshot was recorded when it arrived.
    private func record(_ results: [AccountUsage]) {
        for result in results {
            guard let snapshot = result.snapshot else { continue }
            history[result.account.key, default: AccountHistory()].record(snapshot)
        }
        let listed = Set(results.map(\.account.key))
        history = history.filter { listed.contains($0.key) }
        try? historyFile?.save(history)
    }

    func start() {
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        // Keep firing while a menu tracks the run loop in event-tracking mode.
        RunLoop.main.add(timer, forMode: .common)
        timer.tolerance = interval * 0.1
        self.timer = timer

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // Timers do not fire while asleep; the on-screen value is old the
            // instant the lid opens.
            Task { @MainActor in self?.refresh() }
        }

        Task {
            // Label grants older versions saved without an email.
            await client.tokens.identifyUnlabeled()
            refresh()
        }
    }

    /// - Parameter trigger: `.panelOpened` fetches only accounts whose last
    ///   fetch failed. Accounts cooling down after a 429 are skipped either way.
    func refresh(_ trigger: FetchPolicy.Trigger = .scheduled) {
        now = Date()
        guard !isRefreshing else { return }

        let previous = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0) })
        let skipping = Set(accounts.filter { state in
            !FetchPolicy.shouldFetch(
                FetchPolicy.State(hasSnapshot: state.snapshot != nil, failed: state.error != nil, coolingUntil: state.coolingUntil),
                trigger: trigger
            )
        }.map(\.id))
        // Nothing due. A panel opened right after a sign-in still lists the
        // new account, so only skip the round trip when the listing is current.
        if !accounts.isEmpty, skipping.count == accounts.count, trigger == .panelOpened, lastError == nil {
            return
        }
        isRefreshing = true

        Task {
            defer { isRefreshing = false }
            do {
                let results = try await client.fetchAll(skipping: skipping)
                accounts = results.map { result in
                    let old = previous[result.account.key]
                    if case .skipped = result.result {
                        return AccountState(account: result.account, snapshot: old?.snapshot, error: old?.error, coolingUntil: old?.coolingUntil)
                    }
                    return AccountState(
                        account: result.account,
                        snapshot: result.snapshot ?? old?.snapshot,
                        error: result.error,
                        coolingUntil: FetchPolicy.cooldown(after: result.result)
                    )
                }
                record(results)
                lastError = nil
            } catch {
                if case TokenError.signInRequired = error { accounts = [] }
                lastError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
            now = Date()
        }
    }

    // MARK: - Accounts

    private(set) var isSigningIn = false
    private(set) var signInError: String?
    private var signInTask: Task<Void, Never>?

    /// Opens the browser to sign in. Signing in to an account already listed
    /// renews it; any other account is added.
    func signIn() {
        guard !isSigningIn else { return }
        isSigningIn = true
        signInError = nil
        signInTask = Task {
            defer { isSigningIn = false; signInTask = nil }
            do {
                _ = try await SignIn(tokens: client.tokens).run { url in
                    DispatchQueue.main.async { NSWorkspace.shared.open(url) }
                }
                refresh()
            } catch is CancellationError {
                // Nothing to report.
            } catch {
                signInError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    func cancelSignIn() {
        signInTask?.cancel()
    }

    func remove(_ state: AccountState) {
        Task {
            do {
                try await client.tokens.remove(key: state.account.key)
                accounts.removeAll { $0.id == state.id }
                refresh()
            } catch {
                signInError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    // MARK: - Launch at login

    var launchesAtLogin: Bool {
        SMAppService.mainApp.status == .enabled
    }

    /// - Returns: a message to surface when the request could not be honored.
    func setLaunchesAtLogin(_ enabled: Bool) -> String? {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            return nil
        } catch {
            return "Could not update Launch at Login: \(error.localizedDescription)"
        }
    }
}
