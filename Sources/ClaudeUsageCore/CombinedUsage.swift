import Foundation

/// One account's latest fetch: its numbers, or why they could not be read.
public struct AccountUsage: Equatable, Sendable, Identifiable {
    public enum Result: Equatable, Sendable {
        case success(UsageSnapshot)
        /// `retryAfter` is set for a 429, when the server said when to retry.
        case failure(String, retryAfter: Date? = nil)
        /// Not fetched this time; the caller keeps what it had.
        case skipped
    }

    public let account: Account
    public let result: Result

    public var id: String { account.key }

    public var snapshot: UsageSnapshot? {
        if case .success(let snapshot) = result { return snapshot }
        return nil
    }

    public var error: String? {
        if case .failure(let message, _) = result { return message }
        return nil
    }

    public init(account: Account, result: Result) {
        self.account = account
        self.result = result
    }
}

extension UsageSnapshot {
    /// Usage across several accounts as one pool.
    ///
    /// Accounts on the same plan have the same limits, so the pool's share used
    /// is the average of each account's share. Each window resets when its
    /// soonest account resets, because that is when capacity next frees up.
    /// Credits add up, and keep a cap only when every account has one.
    ///
    /// - Returns: nil when no snapshot is given.
    public static func combined(_ snapshots: [UsageSnapshot]) -> UsageSnapshot? {
        guard !snapshots.isEmpty else { return nil }
        if snapshots.count == 1 { return snapshots[0] }

        func pool(_ windows: [LimitWindow?]) -> LimitWindow? {
            let present = windows.compactMap { $0 }
            guard !present.isEmpty else { return nil }
            // A missing window counts as unused capacity, not as absent.
            let percent = present.map(\.percent).reduce(0, +) / Double(windows.count)
            return LimitWindow(percent: percent, resetsAt: present.compactMap(\.resetsAt).min())
        }

        let credits = snapshots.compactMap(\.credits)
        var pooledCredits: CreditsInfo?
        if !credits.isEmpty, Set(credits.map(\.currency)).count == 1 {
            let limits = credits.compactMap(\.limit)
            pooledCredits = CreditsInfo(
                used: credits.map(\.used).reduce(0, +),
                limit: limits.count == credits.count ? limits.reduce(0, +) : nil,
                currency: credits[0].currency
            )
        }

        return UsageSnapshot(
            fiveHour: pool(snapshots.map(\.fiveHour)),
            weekly: pool(snapshots.map(\.weekly)),
            credits: pooledCredits,
            fetchedAt: snapshots.map(\.fetchedAt).min() ?? Date()
        )
    }
}

extension Forecast {
    /// One account's part in a pooled forecast.
    public enum Member: Equatable, Sendable {
        /// The account has no such window, which counts as unused capacity.
        case idle
        /// The account has the window but not enough history yet.
        case unknown
        case known(Forecast)

        /// - Parameter window: the account's latest reading of this window.
        public init(window: LimitWindow?, history: UsageHistory?, now: Date = Date()) {
            guard let window else { self = .idle; return }
            if let forecast = history?.forecast(now: now) {
                self = .known(forecast)
            } else if window.percent == 0, window.resetsAt == nil {
                // The server reports an unstarted window as 0% with no reset.
                self = .idle
            } else {
                self = .unknown
            }
        }
    }

    /// The forecast for several accounts as one pool, matching
    /// `UsageSnapshot.combined`: the pool's share is the average share, so its
    /// pace is the summed pace over the pool size. When one account fills up,
    /// work moves to the others at the same total pace. The pool resets when
    /// its soonest account resets.
    ///
    /// - Returns: nil when any account's pace is unknown, since the pool's
    ///   pace would be a guess.
    public static func pooled(_ members: [Member]) -> Forecast? {
        var known: [Forecast] = []
        for member in members {
            switch member {
            case .unknown: return nil
            case .idle: continue
            case .known(let forecast): known.append(forecast)
            }
        }
        guard let anchor = known.map(\.at).max(), let reset = known.map(\.resetsAt).min() else { return nil }
        let size = Double(members.count)
        // Bring every reading to the same moment before averaging.
        let percent = known
            .map { min(100, $0.percent + $0.ratePerHour * anchor.timeIntervalSince($0.at) / 3600) }
            .reduce(0, +) / size
        let rate = known.map(\.ratePerHour).reduce(0, +) / size
        return Forecast(percent: percent, at: anchor, ratePerHour: rate, resetsAt: reset)
    }
}

extension UsageHistory {
    /// The pool's share over time, for drawing. Each reading time takes every
    /// account's latest reading at or before it, so the series starts once all
    /// accounts have one.
    ///
    /// - Parameter members: nil for an account without this window, which
    ///   counts as unused capacity.
    public static func pooledSeries(_ members: [UsageHistory?]) -> [UsageSample] {
        let present = members.compactMap { $0 }
        guard !present.isEmpty, present.allSatisfy({ !$0.samples.isEmpty }) else { return [] }
        let start = present.map { $0.samples[0].at }.max()!
        let times = Set(present.flatMap { $0.samples.map(\.at) }).filter { $0 >= start }.sorted()
        return times.map { time in
            let total = present
                .map { history in history.samples.last { $0.at <= time }?.percent ?? 0 }
                .reduce(0, +)
            return UsageSample(at: time, percent: total / Double(members.count))
        }
    }
}

extension UsageClient {
    static func message(for error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}

/// Decides which accounts a refresh fetches, so the panel can be opened and
/// closed freely without tripping the usage endpoint's rate limit.
public enum FetchPolicy {
    public enum Trigger: Sendable {
        /// The timer or waking from sleep.
        case scheduled
        /// The panel opening: fetch only accounts whose last fetch failed.
        case panelOpened
        /// The Refresh button: fetch every account, even one cooling down.
        case manual
    }

    /// How long to leave an account alone after a 429 without `Retry-After`.
    public static let rateLimitBackoff: TimeInterval = 120

    public struct State: Sendable {
        public var hasSnapshot: Bool
        public var failed: Bool
        /// No request before this, whatever triggered the refresh.
        public var coolingUntil: Date?

        public init(hasSnapshot: Bool, failed: Bool, coolingUntil: Date?) {
            self.hasSnapshot = hasSnapshot
            self.failed = failed
            self.coolingUntil = coolingUntil
        }
    }

    /// - Returns: whether to fetch this account now.
    public static func shouldFetch(_ state: State?, trigger: Trigger, now: Date = Date()) -> Bool {
        guard let state else { return true }
        if trigger == .manual { return true }
        if let until = state.coolingUntil, until > now { return false }
        switch trigger {
        case .scheduled, .manual: return true
        case .panelOpened: return state.failed || !state.hasSnapshot
        }
    }

    /// When an account may be asked again after a failed fetch.
    public static func cooldown(after result: AccountUsage.Result, now: Date = Date()) -> Date? {
        guard case .failure(_, let retryAfter) = result else { return nil }
        guard let retryAfter else { return nil }
        return max(retryAfter, now.addingTimeInterval(10))
    }
}
