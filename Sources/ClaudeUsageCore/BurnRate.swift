import Foundation

/// The two limit windows the usage endpoint reports.
public enum LimitKind: String, Codable, CaseIterable, Sendable {
    case fiveHour
    case weekly

    public var duration: TimeInterval {
        switch self {
        case .fiveHour: return 5 * 3600
        case .weekly: return 7 * 86400
        }
    }

    /// A sample's weight in the fit halves with every this much age.
    var halfLife: TimeInterval {
        switch self {
        case .fiveHour: return 3600
        case .weekly: return 86400
        }
    }

    /// No forecast until the readings cover this much of the window. The
    /// first prompt of a window is often a large one, and extrapolating it
    /// alone would warn at the start of most windows.
    public var minimumSpan: TimeInterval { duration / 10 }

    /// Kept samples sit at least this far apart, except the newest.
    var spacing: TimeInterval { duration / 240 }

    static let maxSamples = 300
}

extension UsageSnapshot {
    public func window(_ kind: LimitKind) -> LimitWindow? {
        switch kind {
        case .fiveHour: return fiveHour
        case .weekly: return weekly
        }
    }
}

public struct UsageSample: Codable, Equatable, Sendable {
    public let at: Date
    public let percent: Double

    public init(at: Date, percent: Double) {
        self.at = at
        self.percent = percent
    }
}

/// Recent readings of one window for one account, limited to the current
/// window: anything from before its last reset is dropped.
public struct UsageHistory: Codable, Equatable, Sendable {
    public let kind: LimitKind
    public private(set) var samples: [UsageSample] = []
    public private(set) var resetsAt: Date?

    /// Usage never falls inside a window, so a drop larger than this is a reset.
    static let dropTolerance = 1.0
    /// Readings stamped this far past `now` are ignored as clock skew.
    static let futureTolerance: TimeInterval = 60

    public init(kind: LimitKind) {
        self.kind = kind
    }

    /// When the current window began, if the server gave its reset.
    public var windowStart: Date? {
        resetsAt.map { $0.addingTimeInterval(-kind.duration) }
    }

    public mutating func record(_ window: LimitWindow, at date: Date) {
        // Anything stamped at or after this reading was taken while the clock
        // ran ahead, so the newest reading wins.
        samples.removeAll { $0.at >= date }
        if let last = samples.last, window.percent < last.percent - Self.dropTolerance {
            samples.removeAll()
        }
        // Both reset times come from the server, so a moved reset marks a new
        // window even when the local clock disagrees with the server's.
        if let old = resetsAt, let new = window.resetsAt, new.timeIntervalSince(old) > kind.duration / 20 {
            samples.removeAll()
        }
        resetsAt = window.resetsAt
        if let start = windowStart {
            samples.removeAll { $0.at < start }
            guard date >= start else { return }
        }

        let sample = UsageSample(at: date, percent: window.percent)
        if samples.count >= 2, date.timeIntervalSince(samples[samples.count - 2].at) < kind.spacing {
            samples[samples.count - 1] = sample
        } else {
            samples.append(sample)
        }
        if samples.count > LimitKind.maxSamples {
            samples.removeFirst(samples.count - LimitKind.maxSamples)
        }
    }

    /// - Returns: nil until there is enough history to say anything, or once
    ///   the window this history describes has reset.
    public func forecast(now: Date = Date()) -> Forecast? {
        let samples = samples.filter { $0.at <= now.addingTimeInterval(Self.futureTolerance) }
        guard let first = samples.first, let latest = samples.last else { return nil }
        let reset = resetsAt ?? latest.at.addingTimeInterval(kind.duration)
        guard reset > now else { return nil }

        guard samples.count >= 3,
              latest.at.timeIntervalSince(first.at) >= kind.minimumSpan,
              let slope = Self.weightedSlope(samples, halfLife: kind.halfLife)
        else { return nil }

        return Forecast(percent: latest.percent, at: latest.at, ratePerHour: max(0, slope), resetsAt: reset)
    }

    /// Least-squares slope in percent per hour, with weights that decay with
    /// age. Usage arrives in bursts, so an unweighted fit over the last few
    /// minutes swings between idle and busy, while a decayed fit over the
    /// whole window follows the current pace and still damps single bursts.
    static func weightedSlope(_ points: [UsageSample], halfLife: TimeInterval) -> Double? {
        guard let end = points.last?.at else { return nil }
        let xs = points.map { $0.at.timeIntervalSince(end) / 3600 }
        let ws = points.map { pow(0.5, -$0.at.timeIntervalSince(end) / halfLife) }
        let total = ws.reduce(0, +)
        guard total > 0 else { return nil }
        let meanX = zip(ws, xs).map { $0 * $1 }.reduce(0, +) / total
        let meanY = zip(ws, points).map { $0 * $1.percent }.reduce(0, +) / total
        var covariance = 0.0
        var variance = 0.0
        for (index, point) in points.enumerated() {
            let dx = xs[index] - meanX
            covariance += ws[index] * dx * (point.percent - meanY)
            variance += ws[index] * dx * dx
        }
        guard variance > 1e-9 else { return nil }
        return covariance / variance
    }
}

/// Where a window is heading at its current pace.
public struct Forecast: Equatable, Sendable {
    /// The reading the projection starts from.
    public let percent: Double
    public let at: Date
    /// Never negative: flat or falling usage projects as zero.
    public let ratePerHour: Double
    /// The window's reset, or a full window after `at` when the server gave none.
    public let resetsAt: Date

    public init(percent: Double, at: Date, ratePerHour: Double, resetsAt: Date) {
        self.percent = percent
        self.at = at
        self.ratePerHour = ratePerHour
        self.resetsAt = resetsAt
    }

    /// When usage reaches 100% at this pace, whether or not the window resets first.
    public var exhaustedAt: Date? {
        if percent >= 100 { return at }
        guard ratePerHour > 0 else { return nil }
        return at.addingTimeInterval((100 - percent) / ratePerHour * 3600)
    }

    /// `exhaustedAt`, only when it comes before the reset.
    public var runsOutAt: Date? {
        guard let exhaustedAt, exhaustedAt < resetsAt else { return nil }
        return exhaustedAt
    }
}

/// Both windows' history for one account.
public struct AccountHistory: Codable, Equatable, Sendable {
    public private(set) var fiveHour = UsageHistory(kind: .fiveHour)
    public private(set) var weekly = UsageHistory(kind: .weekly)

    public init() {}

    public subscript(kind: LimitKind) -> UsageHistory {
        switch kind {
        case .fiveHour: return fiveHour
        case .weekly: return weekly
        }
    }

    /// Records a fresh fetch. Pass only new snapshots: a reading recorded twice
    /// replaces itself, but an old one would rewind the history.
    public mutating func record(_ snapshot: UsageSnapshot) {
        if let window = snapshot.fiveHour { fiveHour.record(window, at: snapshot.fetchedAt) }
        if let window = snapshot.weekly { weekly.record(window, at: snapshot.fetchedAt) }
    }
}

/// Keeps every account's history across launches, so a forecast is ready
/// right away instead of after a fresh run of samples.
public struct HistoryFile: Sendable {
    public let url: URL

    private struct Contents: Codable {
        var version = 1
        var accounts: [String: AccountHistory]
    }

    public init(url: URL) {
        self.url = url
    }

    /// `~/Library/Application Support/ClaudeUsage/history.json`
    public static var standard: HistoryFile? {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return HistoryFile(url: support.appendingPathComponent("ClaudeUsage/history.json"))
    }

    /// - Returns: an empty history when the file is missing or unreadable.
    public func load() -> [String: AccountHistory] {
        guard let data = try? Data(contentsOf: url),
              let contents = try? JSONDecoder().decode(Contents.self, from: data),
              contents.version == 1
        else { return [:] }
        return contents.accounts
    }

    public func save(_ accounts: [String: AccountHistory]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(Contents(accounts: accounts)).write(to: url, options: .atomic)
    }
}
