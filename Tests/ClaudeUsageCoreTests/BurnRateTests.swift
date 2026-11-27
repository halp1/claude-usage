import Foundation
import Testing
@testable import ClaudeUsageCore

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
private let hour: TimeInterval = 3600

private func at(_ hours: Double) -> Date { t0.addingTimeInterval(hours * hour) }

/// Readings every two minutes, like the app's poll, from `percent(hours)`.
private func history(
    _ kind: LimitKind = .fiveHour,
    from start: Double, to end: Double, every step: Double = 2.0 / 60,
    resetsAt reset: @escaping (Double) -> Date?,
    percent: (Double) -> Double
) -> UsageHistory {
    var history = UsageHistory(kind: kind)
    var h = start
    while h <= end + 1e-9 {
        history.record(LimitWindow(percent: percent(h), resetsAt: reset(h)), at: at(h))
        h += step
    }
    return history
}

private func history(
    _ kind: LimitKind = .fiveHour, from start: Double, to end: Double, every step: Double = 2.0 / 60,
    resetsAt reset: Double?, percent: (Double) -> Double
) -> UsageHistory {
    history(kind, from: start, to: end, every: step, resetsAt: { _ in reset.map(at) }, percent: percent)
}

private enum Expect: CustomStringConvertible {
    case none
    case safe(rate: ClosedRange<Double>)
    case runsOut(rate: ClosedRange<Double>, atHour: ClosedRange<Double>)

    var description: String {
        switch self {
        case .none: return "no forecast"
        case .safe(let rate): return "safe at \(rate)%/h"
        case .runsOut(let rate, let when): return "\(rate)%/h, out at \(when)h"
        }
    }
}

private struct Case: CustomStringConvertible {
    let name: String
    let history: UsageHistory
    let now: Double
    let expect: Expect
    var description: String { name }
}

/// A five-hour window from hour 0 to hour 5.
private let cases: [Case] = [
    Case(
        name: "steep burn runs out before the reset",
        history: history(from: 1, to: 2, resetsAt: 5) { 20 + 30 * ($0 - 1) },
        now: 2,
        expect: .runsOut(rate: 29...31, atHour: 3.6...3.75)
    ),
    Case(
        name: "steady pace that lands after the reset is safe",
        history: history(from: 1, to: 2, resetsAt: 5) { 10 * $0 },
        now: 2,
        expect: .safe(rate: 9.5...10.5)
    ),
    Case(
        name: "flat usage has no pace",
        history: history(from: 1, to: 3, resetsAt: 5) { _ in 40 },
        now: 3,
        expect: .safe(rate: 0...0.5)
    ),
    Case(
        name: "busy then idle settles toward zero instead of the window average",
        history: history(from: 0.5, to: 4, resetsAt: 5) { $0 < 1.5 ? 60 * ($0 - 0.5) : 60 },
        now: 4,
        expect: .safe(rate: 0...8)
    ),
    Case(
        name: "idle then busy follows the current pace",
        history: history(from: 0.5, to: 3, resetsAt: 5) { $0 < 2 ? 10 : 10 + 50 * ($0 - 2) },
        now: 3,
        expect: .runsOut(rate: 20...50, atHour: 3.8...5)
    ),
    Case(
        name: "a reset mid-history keeps only the new window",
        history: history(from: 3, to: 6, resetsAt: { $0 < 5 ? at(5) : at(10) }) { $0 < 5 ? 80 + 5 * ($0 - 3) : 10 * ($0 - 5) },
        now: 6,
        expect: .safe(rate: 8...12)
    ),
    Case(
        name: "just after a reset there is too little history",
        history: history(from: 3, to: 5.1, resetsAt: { $0 < 5 ? at(5) : at(10) }) { $0 < 5 ? 90 : 3 },
        now: 5.1,
        expect: .none
    ),
    Case(
        name: "one reading is not a forecast",
        history: history(from: 2, to: 2, resetsAt: 5) { _ in 50 },
        now: 2,
        expect: .none
    ),
    Case(
        name: "two readings a poll apart are not a forecast even late in a window",
        history: history(from: 3, to: 3.04, resetsAt: 5) { _ in 70 },
        now: 3.04,
        expect: .none
    ),
    Case(
        name: "sparse readings still forecast",
        history: history(from: 1, to: 2, every: 0.5, resetsAt: 5) { 25 * $0 },
        now: 2,
        expect: .runsOut(rate: 22...28, atHour: 3.8...4.2)
    ),
    Case(
        name: "a window that has already reset forecasts nothing",
        history: history(from: 1, to: 2, resetsAt: 5) { 30 * $0 },
        now: 5.5,
        expect: .none
    ),
    Case(
        name: "a full window is out now",
        history: history(from: 1, to: 2, resetsAt: 5) { min(100, 60 * $0) },
        now: 2,
        expect: .runsOut(rate: 0...100, atHour: 1.9...2)
    ),
    Case(
        name: "weekly window with a slow steady pace is safe",
        history: history(.weekly, from: 24, to: 48, every: 0.5, resetsAt: 168) { $0 * 0.4 },
        now: 48,
        expect: .safe(rate: 0.3...0.5)
    ),
]

@Test(arguments: cases)
private func forecastsAWindowFromItsHistory(_ c: Case) throws {
    let forecast = c.history.forecast(now: at(c.now))
    switch c.expect {
    case .none:
        #expect(forecast == nil)
    case .safe(let rate):
        let forecast = try #require(forecast)
        #expect(rate.contains(forecast.ratePerHour), "rate \(forecast.ratePerHour)")
        #expect(forecast.runsOutAt == nil)
    case .runsOut(let rate, let when):
        let forecast = try #require(forecast)
        #expect(rate.contains(forecast.ratePerHour), "rate \(forecast.ratePerHour)")
        let out = try #require(forecast.runsOutAt)
        let hours = out.timeIntervalSince(t0) / hour
        #expect(when.contains(hours), "out at \(hours)h")
    }
}

@Test func historyDropsStaleAndSkewedReadings() {
    var history = UsageHistory(kind: .fiveHour)
    // From before this window began, so it can never count.
    history.record(LimitWindow(percent: 5, resetsAt: at(5)), at: at(-0.5))
    #expect(history.samples.isEmpty)

    history.record(LimitWindow(percent: 10, resetsAt: at(5)), at: at(1))
    history.record(LimitWindow(percent: 20, resetsAt: at(5)), at: at(2))
    // The clock jumped back: the reading stamped "later" was taken while it
    // ran ahead, so it gives way to the new one.
    history.record(LimitWindow(percent: 22, resetsAt: at(5)), at: at(1.5))
    #expect(history.samples.map(\.percent) == [10, 22])

    // Usage that falls without the reset moving still means a new window.
    history.record(LimitWindow(percent: 2, resetsAt: at(5)), at: at(1.6))
    #expect(history.samples.map(\.percent) == [2])

    // Readings far ahead of now are ignored rather than trusted.
    var ahead = UsageHistory(kind: .fiveHour)
    for h in stride(from: 1.0, through: 2.0, by: 0.1) {
        ahead.record(LimitWindow(percent: 10 * h, resetsAt: at(5)), at: at(h))
    }
    ahead.record(LimitWindow(percent: 99, resetsAt: at(5)), at: at(4))
    #expect(ahead.forecast(now: at(2))?.percent == 20)
}

@Test func historyStaysSmall() {
    let long = history(.weekly, from: 0, to: 160, every: 2.0 / 60, resetsAt: 168) { $0 * 0.5 }
    #expect(long.samples.count <= LimitKind.maxSamples)
    #expect(long.samples.last?.at == at(160), "the newest reading is always kept")
}

private func known(_ percent: Double, rate: Double, atHour: Double = 2, reset: Double = 5) -> Forecast.Member {
    .known(Forecast(percent: percent, at: at(atHour), ratePerHour: rate, resetsAt: at(reset)))
}

private let pools: [(name: String, members: [Forecast.Member], percent: Double?, rate: Double?, runsOut: Bool)] = [
    ("one heavy account in a pool of two is half the pace", [known(60, rate: 30), known(0, rate: 0)], 30, 15, false),
    ("two heavy accounts run the pool out", [known(60, rate: 30), known(70, rate: 30)], 65, 30, true),
    ("an account without the window counts as empty capacity", [known(80, rate: 30), .idle], 40, 15, false),
    ("an account with no history yet makes the pool unknown", [known(60, rate: 30), .unknown], nil, nil, false),
    ("readings taken at different times meet at the newest", [known(40, rate: 10, atHour: 1), known(40, rate: 0)], 45, 5, false),
    ("the soonest reset ends the pool's window", [known(80, rate: 20, reset: 2.8), known(80, rate: 20, reset: 9)], 80, 20, false),
]

@Test(arguments: pools.indices)
func poolsAccountsLikeTheCombinedSnapshot(_ index: Int) throws {
    let pool = pools[index]
    let forecast = Forecast.pooled(pool.members)
    guard let percent = pool.percent, let rate = pool.rate else {
        #expect(forecast == nil, "\(pool.name)")
        return
    }
    let result = try #require(forecast, "\(pool.name)")
    #expect(abs(result.percent - percent) < 0.01, "\(pool.name)")
    #expect(abs(result.ratePerHour - rate) < 0.01, "\(pool.name)")
    #expect((result.runsOutAt != nil) == pool.runsOut, "\(pool.name)")
}

@Test func pooledMembersClassifyTheirWindow() {
    let busy = history(from: 1, to: 2, resetsAt: 5) { 30 * $0 }
    let now = at(2)
    #expect(Forecast.Member(window: nil, history: busy, now: now) == .idle)
    #expect(Forecast.Member(window: LimitWindow(percent: 0, resetsAt: nil), history: nil, now: now) == .idle)
    #expect(Forecast.Member(window: LimitWindow(percent: 30, resetsAt: at(5)), history: nil, now: now) == .unknown)
    guard case .known = Forecast.Member(window: LimitWindow(percent: 60, resetsAt: at(5)), history: busy, now: now) else {
        Issue.record("a member with history should be known")
        return
    }
}

@Test func historyFileRoundTripsAndToleratesGarbage() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("burn-rate-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = HistoryFile(url: dir.appendingPathComponent("history.json"))
    #expect(file.load().isEmpty)

    var account = AccountHistory()
    account.record(UsageSnapshot(fiveHour: LimitWindow(percent: 12, resetsAt: at(5)), weekly: LimitWindow(percent: 3, resetsAt: at(100)), credits: nil, fetchedAt: at(1)))
    try file.save(["me@example.com": account])
    #expect(file.load() == ["me@example.com": account])

    try Data("not json".utf8).write(to: file.url)
    #expect(file.load().isEmpty)
}

@Test func pooledSeriesStartsWhenEveryAccountHasAReading() {
    var a = UsageHistory(kind: .fiveHour)
    var b = UsageHistory(kind: .fiveHour)
    a.record(LimitWindow(percent: 10, resetsAt: at(5)), at: at(1))
    a.record(LimitWindow(percent: 20, resetsAt: at(5)), at: at(2))
    b.record(LimitWindow(percent: 40, resetsAt: at(5)), at: at(1.5))
    b.record(LimitWindow(percent: 60, resetsAt: at(5)), at: at(2.5))

    // An account without the window counts as an empty third of the pool.
    let series = UsageHistory.pooledSeries([a, b, nil])
    #expect(series.map(\.at) == [at(1.5), at(2), at(2.5)])
    #expect(series.map(\.percent) == [50.0 / 3, 20, 80.0 / 3])
    #expect(UsageHistory.pooledSeries([a, UsageHistory(kind: .fiveHour)]).isEmpty)
}
