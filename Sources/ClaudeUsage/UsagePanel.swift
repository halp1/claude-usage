import ClaudeUsageCore
import SwiftUI

extension Severity {
    var color: Color {
        switch self {
        case .normal: return Color(nsColor: .systemBlue)
        case .warning: return Color(nsColor: .systemYellow)
        case .critical: return Color(nsColor: .systemRed)
        }
    }
}

/// A titled row with its percentage and a capsule meter, mirroring `/usage`.
private struct LimitRow: View {
    let title: String
    let percent: Double
    let detail: String
    var trend: UsageStore.Trend?
    var now = Date()

    private var runsOutAt: Date? {
        guard percent < 100, let date = trend?.forecast?.runsOutAt, date > now else { return nil }
        return date
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                Spacer(minLength: 12)
                Text(detail)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Meter(percent: percent)
            if let trend, trend.samples.count >= 2 {
                Sparkline(trend: trend, color: Severity.forPercent(percent).color)
                    .accessibilityLabel("\(title) history")
            }
            if let runsOutAt {
                Text(Format.runsOut(at: runsOutAt, now: now))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Severity.forPercent(percent, runsOut: true).color)
                    .monospacedDigit()
            }
        }
    }
}

/// A window's readings from its start to its reset on the meter's 0 to 100
/// scale, with the projected pace dashed after the latest reading.
private struct Sparkline: View {
    let trend: UsageStore.Trend
    let color: Color

    var body: some View {
        Canvas { context, size in
            let span = trend.end.timeIntervalSince(trend.start)
            guard span > 0 else { return }
            func point(_ date: Date, _ percent: Double) -> CGPoint {
                let x = min(max(date.timeIntervalSince(trend.start) / span, 0), 1)
                let y = min(max(percent / 100, 0), 1)
                return CGPoint(x: x * size.width, y: (1 - y) * (size.height - 1) + 0.5)
            }
            let points = trend.samples.map { point($0.at, $0.percent) }
            guard let first = points.first, let last = points.last else { return }

            var line = Path()
            line.move(to: first)
            for next in points.dropFirst() { line.addLine(to: next) }

            var area = line
            area.addLine(to: CGPoint(x: last.x, y: size.height))
            area.addLine(to: CGPoint(x: first.x, y: size.height))
            area.closeSubpath()
            context.fill(area, with: .color(color.opacity(0.15)))
            context.stroke(line, with: .color(color.opacity(0.8)), style: StrokeStyle(lineWidth: 1.2, lineJoin: .round))

            if let forecast = trend.forecast, forecast.ratePerHour > 0, forecast.percent < 100 {
                let end = min(forecast.exhaustedAt ?? trend.end, trend.end)
                let percent = forecast.percent + forecast.ratePerHour * end.timeIntervalSince(forecast.at) / 3600
                var projection = Path()
                projection.move(to: point(forecast.at, forecast.percent))
                projection.addLine(to: point(end, percent))
                context.stroke(projection, with: .color(color.opacity(0.45)), style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
            }
        }
        .frame(height: 16)
    }
}

private struct Meter: View {
    let percent: Double

    var body: some View {
        GeometryReader { geometry in
            let fraction = min(max(percent / 100, 0), 1)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.14))
                Capsule()
                    .fill(Severity.forPercent(percent).color)
                    // Keep a sliver visible at 1% so the bar never reads as empty.
                    .frame(width: max(fraction * geometry.size.width, fraction > 0 ? 4 : 0))
            }
        }
        .frame(height: 7)
        .animation(.easeOut(duration: 0.25), value: percent)
    }
}

/// The 5-hour, weekly, and credits rows for one snapshot.
private struct LimitsView: View {
    let snapshot: UsageSnapshot
    let now: Date
    let trend: (LimitKind) -> UsageStore.Trend?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let fiveHour = snapshot.fiveHour {
                LimitRow(
                    title: "5-hour limit",
                    percent: fiveHour.percent,
                    detail: Format.detail(percent: fiveHour.percent, resetsAt: fiveHour.resetsAt, now: now),
                    trend: trend(.fiveHour),
                    now: now
                )
            }
            if let weekly = snapshot.weekly {
                LimitRow(
                    title: "Weekly · all models",
                    percent: weekly.percent,
                    detail: Format.detail(percent: weekly.percent, resetsAt: weekly.resetsAt, now: now),
                    trend: trend(.weekly),
                    now: now
                )
            }
            if let credits = snapshot.credits {
                VStack(alignment: .leading, spacing: 7) {
                    HStack(alignment: .firstTextBaseline) {
                        Text("Usage credits · \(Format.money(credits.used, currency: credits.currency))")
                            .font(.system(size: 13, weight: .semibold))
                        Spacer(minLength: 12)
                        Text(credits.percent.map { Format.percent($0) } ?? "Unlimited")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    if let percent = credits.percent {
                        Meter(percent: percent)
                    }
                }
            }
        }
    }
}

/// One account: its email, its own limits, and its own problems.
private struct AccountSection: View {
    let state: UsageStore.AccountState
    let now: Date
    let trend: (LimitKind) -> UsageStore.Trend?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(state.title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            if let snapshot = state.snapshot {
                LimitsView(snapshot: snapshot, now: now, trend: trend)
                    .opacity(state.isStale ? 0.55 : 1)
            }
            if let error = state.error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct UsagePanel: View {
    @Bindable var store: UsageStore
    @State private var launchAtLogin: Bool = false
    @State private var launchError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if store.accounts.count > 1, let combined = store.combined {
                VStack(alignment: .leading, spacing: 10) {
                    Text("All accounts")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                    LimitsView(snapshot: combined, now: store.now, trend: store.combinedTrend)
                }
                Divider()
            }

            if store.accounts.isEmpty {
                if let error = store.lastError {
                    Text(error)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("Loading…")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
            }

            ForEach(store.accounts) { state in
                AccountSection(state: state, now: store.now, trend: { store.trend(for: state, $0) })
                if state.id != store.accounts.last?.id {
                    Divider()
                }
            }

            footer
        }
        .padding(16)
        .frame(width: 300)
        .onAppear {
            // The status item already refreshed on open; a second call here
            // doubled every open's requests.
            launchAtLogin = store.launchesAtLogin
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()

            HStack(spacing: 8) {
                if store.accounts.isEmpty || store.isSigningIn {
                    Button(store.isSigningIn ? "Waiting for browser…" : "Sign In…") { store.signIn() }
                        .font(.system(size: 12))
                        .disabled(store.isSigningIn)
                }
                if store.isSigningIn {
                    Button("Cancel") { store.cancelSignIn() }
                        .buttonStyle(.plain)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }
            if let signInError = store.signInError {
                Text(signInError)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let launchError {
                Text(launchError)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // An explicit binding rather than `onChange`: syncing this state in
            // `onAppear` would otherwise fire the handler and register a login
            // item the user never asked for.
            Toggle("Launch at login", isOn: Binding(
                get: { launchAtLogin },
                set: { enabled in
                    launchError = store.setLaunchesAtLogin(enabled)
                    // Reflect what the service reports, not what we asked for.
                    launchAtLogin = store.launchesAtLogin
                }
            ))
            .font(.system(size: 12))
            .toggleStyle(.checkbox)

            HStack(spacing: 12) {
                Text(store.combined.map { Format.staleness(since: $0.fetchedAt, now: store.now) } ?? "")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                Spacer(minLength: 0)
                Button("Refresh") { store.refresh(.manual) }
                    .buttonStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .disabled(store.isRefreshing)
            }
        }
    }
}
