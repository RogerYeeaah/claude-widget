import WidgetKit
import SwiftUI

// Widget-side presentation only. The models and the readout/chart views live in Shared/
// because the app's main window renders the same things.

// MARK: - Timeline

struct ClaudeEntry: TimelineEntry {
    let date: Date
    let usage: UsageData
}

struct ClaudeProvider: TimelineProvider {
    func placeholder(in context: Context) -> ClaudeEntry {
        ClaudeEntry(date: Date(), usage: .placeholder)
    }
    func getSnapshot(in context: Context, completion: @escaping (ClaudeEntry) -> Void) {
        if context.isPreview {
            completion(ClaudeEntry(date: Date(), usage: .placeholder))
            return
        }
        Task {
            let usage = await UsageData.fetch()
            completion(ClaudeEntry(date: Date(),
                                   usage: usage.hasPublishedData ? usage : .placeholder))
        }
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<ClaudeEntry>) -> Void) {
        Task {
            let usage = await UsageData.fetch()
            let entry = ClaudeEntry(date: Date(), usage: usage)
            // #19: This .after() policy is only a fallback — the app pushes reloads via
            // reloadAllTimelines() whenever usage-cache.json changes, and the cache itself is
            // throttled to one refresh per 10 min, so polling faster than the push just burns
            // reloads on data that cannot have changed. 30 min ≈ 48/day keeps us inside the
            // WidgetKit daily budget (~40-70/day). Offline (app not running) nothing can change
            // until the app launches and pushes, so 15 min is only a safety net for a missed push.
            let minutes = usage.hasPublishedData ? 30 : 15
            let next = Calendar.current.date(byAdding: .minute, value: minutes, to: Date())!
            completion(Timeline(entries: [entry], policy: .after(next)))
        }
    }
}

// MARK: - Chrome

private struct WidgetHeader: View {
    let fetchedAt: Date?
    var bottomPadding: CGFloat = 10
    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("Claude").font(.headline).foregroundStyle(Theme.claude)
            Spacer()
            // #18: Text(.relative) updates live in the widget without new timeline entries.
            // It renders a bare duration ("3 分鐘"), which right next to a reset countdown
            // reads ambiguously — hence the explicit 前.
            if let t = fetchedAt {
                HStack(spacing: 1) {
                    Text(t, style: .relative)
                    Text("前")
                }
                .font(.caption2)
                .foregroundStyle(isStale(t) ? Color.orange : Color.secondary.opacity(0.7))
            }
        }
        .padding(.bottom, bottomPadding)
    }
}

// Empty states. Both scale with the family: at 14pt padding with a caption label these used
// to leave a Large widget almost entirely blank.
private struct StatusView: View {
    @Environment(\.widgetFamily) private var family
    let icon: String
    let title: String
    var hint: String? = nil

    private var isSmall: Bool { family == .systemSmall }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Claude").font(.headline).foregroundStyle(Theme.claude)
            Spacer()
            HStack {
                Spacer()
                VStack(spacing: isSmall ? 6 : 10) {
                    Image(systemName: icon)
                        .font(.system(size: isSmall ? 22 : 34))
                        .foregroundStyle(.secondary)
                    Text(title)
                        .font(isSmall ? .caption : .callout)
                        .foregroundStyle(.secondary)
                    if let hint {
                        Text(hint)
                            .font(isSmall ? .caption2 : .caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                }
                Spacer()
            }
            Spacer()
        }
        .padding(14)
        .containerBackground(for: .widget) { Color.clear }
    }
}

// usage.json absent — the app has never published, so it has never run.
// #U3: widgetURL below launches it.
private struct NoDataView: View {
    var body: some View {
        StatusView(icon: "app.dashed", title: "尚未有資料", hint: "點擊開啟 ClaudeWidget")
    }
}

// App has published, but Claude Code hasn't written a usable cache yet.
private struct WaitingView: View {
    var body: some View {
        StatusView(icon: "clock", title: "等待資料")
    }
}

// MARK: - Widget Views

struct SmallView: View {
    let entry: ClaudeEntry
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            WidgetHeader(fetchedAt: entry.usage.fetchedAt)
            UsageColumn(label: "5 小時", window: entry.usage.claudeFive)
            Spacer().frame(height: 10)
            UsageColumn(label: "每週", window: entry.usage.claudeSeven, tintColor: Theme.weekly)
        }
        .padding(14)
        .containerBackground(for: .widget) { Color.clear }
    }
}

struct MediumView: View {
    let entry: ClaudeEntry

    private var sparkPoints: [HistoryPoint] {
        let cutoff = Date().addingTimeInterval(-4 * 3600)
        let recent = entry.usage.history.filter { $0.date >= cutoff }
        let span = (recent.last?.ts ?? 0) - (recent.first?.ts ?? 0)
        // Fallback to full history when recent data spans less than 30 min
        guard recent.count >= 3, span > 1_800_000 else {
            return Array(entry.usage.history.suffix(24))
        }
        return recent
    }

    private var lastFiveReset: Date? {
        ResetMarkers.fiveResets(before: entry.usage.claudeFive?.resetAt,
                               since: Date().addingTimeInterval(-4 * 3600)).last
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            WidgetHeader(fetchedAt: entry.usage.fetchedAt)
            HStack(alignment: .top, spacing: 20) {
                UsageColumn(label: "5 小時", window: entry.usage.claudeFive)
                Divider()
                UsageColumn(label: "每週", window: entry.usage.claudeSeven, tintColor: Theme.weekly)
            }
            if sparkPoints.count >= 3 {
                Spacer().frame(height: 8)
                SparklineChart(points: sparkPoints, lastFiveReset: lastFiveReset).frame(height: 22)
            }
        }
        .padding(14)
        .containerBackground(for: .widget) { Color.clear }
    }
}

struct LargeView: View {
    let entry: ClaudeEntry

    private var windowStart: Date { Date().addingTimeInterval(-8 * 3600) }
    private var chartPoints: [HistoryPoint] {
        entry.usage.history.filter { $0.date >= windowStart }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            WidgetHeader(fetchedAt: entry.usage.fetchedAt, bottomPadding: 12)
            HStack(alignment: .top, spacing: 20) {
                UsageColumn(label: "5 小時", window: entry.usage.claudeFive)
                Divider()
                UsageColumn(label: "每週", window: entry.usage.claudeSeven, tintColor: Theme.weekly)
            }
            Spacer().frame(height: 14)
            ChartLegend()  // #U5
            Spacer().frame(height: 6)
            if chartPoints.count >= 3 {
                FullChart(points: chartPoints,
                          fiveResets: ResetMarkers.fiveResets(before: entry.usage.claudeFive?.resetAt,
                                                              since: windowStart),
                          lastSevenReset: ResetMarkers.lastSevenReset(before: entry.usage.claudeSeven?.resetAt,
                                                                      since: windowStart))
                    .frame(maxHeight: .infinity)
            } else {
                HStack {
                    Spacer()
                    Text("收集紀錄中…").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                }
                .frame(maxHeight: .infinity)
            }
        }
        .padding(14)
        .containerBackground(for: .widget) { Color.clear }
    }
}

struct ClaudeWidgetView: View {
    @Environment(\.widgetFamily) var family
    let entry: ClaudeEntry
    var body: some View {
        content
            // #U3: tapping the widget opens the app (handled via onOpenURL in AppMain)
            .widgetURL(URL(string: "claudewidget://open"))
    }

    @ViewBuilder private var content: some View {
        if !entry.usage.hasPublishedData {
            NoDataView()
        } else if !entry.usage.hasData {
            // #22: App has published but Claude Code hasn't written a usable cache yet
            WaitingView()
        } else {
            switch family {
                case .systemMedium: MediumView(entry: entry)
                case .systemLarge:  LargeView(entry: entry)
                default:            SmallView(entry: entry)
            }
        }
    }
}

// MARK: - Widget

struct ClaudeWidget: Widget {
    let kind = "ClaudeUsageWidget"
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: ClaudeProvider()) { entry in
            ClaudeWidgetView(entry: entry)
        }
        .configurationDisplayName("Claude 用量")
        .description("Claude Code 用量")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}
