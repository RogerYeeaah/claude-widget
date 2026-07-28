import Charts
import SwiftUI

// Usage readouts and trend charts, shared by the widget and the app's main window.

private func segments(_ points: [HistoryPoint], gap: TimeInterval = 300) -> [[HistoryPoint]] {
    guard !points.isEmpty else { return [] }
    var result: [[HistoryPoint]] = [[points[0]]]
    for i in 1..<points.count {
        if points[i].date.timeIntervalSince(points[i - 1].date) > gap { result.append([]) }
        result[result.count - 1].append(points[i])
    }
    return result
}

private func yDomain(_ points: [HistoryPoint]) -> ClosedRange<Double> {
    let values = points.flatMap { [$0.five, $0.seven].compactMap { $0 } }
    let dataMax = values.max() ?? 0
    // #20: 1.25× headroom instead of 2× — reduces empty whitespace
    let top = min(ceil(max(dataMax * 1.25, 10) / 5) * 5, 100)
    return 0...top
}

struct UsageColumn: View {
    let label: String
    let window: UsageWindow?
    var tintColor: Color = Theme.claude

    private var pct: Double { window?.percent ?? 0 }
    private var valueColor: Color { Theme.usageColor(pct, fallback: tintColor) }
    private var isWarning: Bool { window != nil && pct >= 85 }
    // At 100% requests are actually being rejected — a different situation from "nearly
    // out", and it used to render identically (same red, same triangle).
    private var isAtLimit: Bool { window != nil && pct >= 100 }

    private var a11yLabel: String {
        guard window != nil else { return "\(label) 無資料" }
        let state = isAtLimit ? "，已達上限" : (isWarning ? "，接近上限" : "")
        return "\(label) 用量 \(Int(pct.rounded()))%" + state
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(label).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                Spacer()
                HStack(spacing: 3) {
                    // Non-color cue so color-blind users still see the near-limit warning
                    if isWarning {
                        Image(systemName: isAtLimit ? "xmark.octagon.fill"
                                                    : "exclamationmark.triangle.fill")
                            .font(.caption).foregroundStyle(valueColor)
                    }
                    if let w = window {
                        Text("\(Int(w.percent.rounded()))%").foregroundStyle(valueColor)
                    } else {
                        Text("--").foregroundStyle(.secondary)
                    }
                }
                .font(.system(.title2, design: .rounded).weight(.bold))
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.15)).frame(height: 5)
                    Capsule().fill(window != nil ? valueColor : Color.clear)
                        .frame(width: geo.size.width * CGFloat(min(pct, 100) / 100), height: 5)
                }
            }
            .frame(height: 5)
            // #18: Live reset countdown — timerInterval stops at 0 rather than counting up past reset
            Group {
                if let date = window?.resetAt, date > .now {
                    HStack(spacing: 2) {
                        // At the limit this countdown is the only thing that matters: it is
                        // how long until requests work again, not just a window rollover.
                        Text(isAtLimit ? "解除" : "重置")
                            .font(.caption2).foregroundStyle(.secondary)
                        // The weekly window is days out, and timerInterval renders that as
                        // "98:05:05" — unreadable, and the seconds are noise at that range.
                        // Past a day, say when it happens instead of how long it takes.
                        if date.timeIntervalSinceNow > 24 * 3600 {
                            Text(date, format: .dateTime.weekday(.abbreviated).hour().minute())
                                .font(.caption2).foregroundStyle(.secondary)
                        } else {
                            Text(timerInterval: .now...date, countsDown: true)
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                } else {
                    Text(" ").font(.caption2)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(a11yLabel)
    }
}

struct SparklineChart: View {
    let points: [HistoryPoint]
    var lastFiveReset: Date? = nil

    // #11: O(n) single-pass bucket assignment — was O(n × 40)
    private var sampled: [HistoryPoint] {
        guard points.count > 1,
              let first = points.first, let last = points.last else { return points }
        let duration = last.ts - first.ts
        guard duration > 0 else { return points }
        let n = min(points.count, 40)
        let bucketSize = duration / Double(n)
        var fiveBuckets  = [[Double]](repeating: [], count: n)
        var sevenBuckets = [[Double]](repeating: [], count: n)
        for p in points {
            let b = min(Int((p.ts - first.ts) / bucketSize), n - 1)
            if let v = p.five  { fiveBuckets[b].append(v) }
            if let v = p.seven { sevenBuckets[b].append(v) }
        }
        return (0..<n).compactMap { b in
            let fives  = fiveBuckets[b]
            let sevens = sevenBuckets[b]
            guard !fives.isEmpty || !sevens.isEmpty else { return nil }
            let midTs = first.ts + (Double(b) + 0.5) * bucketSize
            return HistoryPoint(
                ts:    midTs,
                date:  Date(timeIntervalSince1970: midTs / 1000),
                five:  fives.isEmpty  ? nil : fives.reduce(0,  +) / Double(fives.count),
                seven: sevens.isEmpty ? nil : sevens.reduce(0, +) / Double(sevens.count)
            )
        }
    }

    private func sparkDomain(for pts: [HistoryPoint]) -> ClosedRange<Double> {
        var filtered = pts
        if let reset = lastFiveReset {
            let postReset = pts.filter { $0.date >= reset }
            if !postReset.isEmpty { filtered = postReset }
        }
        return yDomain(filtered)
    }

    var body: some View {
        let pts = sampled  // #11: compute once — was computed 3× before
        Chart {
            ForEach(pts) { p in
                if let v = p.five {
                    LineMark(x: .value("t", p.date), y: .value("%", v),
                             series: .value("s", "five"))
                        .foregroundStyle(Theme.claude.opacity(0.8))
                        .lineStyle(StrokeStyle(lineWidth: 1.0))
                        .interpolationMethod(.linear)
                }
            }
            if let reset = lastFiveReset {
                RuleMark(x: .value("Reset", reset))
                    .foregroundStyle(Theme.claude.opacity(0.30))  // #U8: was 0.18, too faint on light backgrounds
                    .lineStyle(StrokeStyle(lineWidth: 1))
            }
        }
        .chartYScale(domain: sparkDomain(for: pts))
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .chartLegend(.hidden)
        .accessibilityHidden(true)  // #U2: trend chart is decorative; numbers are read by UsageColumn
    }
}

struct FullChart: View {
    let points: [HistoryPoint]
    var fiveResets: [Date] = []
    var lastSevenReset: Date? = nil

    private var domain: ClosedRange<Double> { yDomain(points) }
    private var topLabel: Int { Int(domain.upperBound.rounded()) }

    // Catmull-Rom spline value at t ∈ (0,1) given four control points
    private func crSpline(_ p0: Double, _ p1: Double, _ p2: Double, _ p3: Double, t: Double) -> Double {
        let t2 = t * t, t3 = t2 * t
        return 0.5 * ((2*p1) + (-p0+p2)*t + (2*p0-5*p1+4*p2-p3)*t2 + (-p0+3*p1-3*p2+p3)*t3)
    }

    // Insert (steps-1) interpolated points between each consecutive pair
    private func crInterp(_ pts: [HistoryPoint], steps: Int = 4) -> [HistoryPoint] {
        guard pts.count >= 2 else { return pts }
        var out: [HistoryPoint] = []
        for i in 0..<(pts.count - 1) {
            out.append(pts[i])
            let p0 = pts[max(0, i - 1)], p1 = pts[i]
            let p2 = pts[i + 1], p3 = pts[min(pts.count - 1, i + 2)]
            for s in 1..<steps {
                let t  = Double(s) / Double(steps)
                let ts = p1.ts + (p2.ts - p1.ts) * t
                // Clamp to [min(p1,p2), max(p1,p2)] to prevent Catmull-Rom overshoot dips
                let five: Double?  = (p1.five  != nil && p2.five  != nil) ? {
                    let lo = min(p1.five!, p2.five!), hi = max(p1.five!, p2.five!)
                    return max(lo, min(hi, crSpline(p0.five  ?? p1.five!, p1.five!, p2.five!, p3.five  ?? p2.five!,  t: t)))
                }() : nil
                let seven: Double? = (p1.seven != nil && p2.seven != nil) ? {
                    let lo = min(p1.seven!, p2.seven!), hi = max(p1.seven!, p2.seven!)
                    return max(lo, min(hi, crSpline(p0.seven ?? p1.seven!, p1.seven!, p2.seven!, p3.seven ?? p2.seven!, t: t)))
                }() : nil
                out.append(HistoryPoint(ts: ts, date: Date(timeIntervalSince1970: ts / 1000),
                                        five: five, seven: seven))
            }
        }
        if let last = pts.last { out.append(last) }
        return out
    }

    // Which 5h window does this date fall in (used as series key to avoid cross-reset connections)
    private func fiveWindowIdx(_ date: Date) -> Int {
        fiveResets.filter { date >= $0 }.count
    }

    // Split segment at every five-reset boundary before interpolating
    private func interpSeg(_ seg: [HistoryPoint]) -> [HistoryPoint] {
        guard !fiveResets.isEmpty else { return crInterp(seg) }
        let boundaries = ([Date.distantPast] + fiveResets.sorted() + [Date.distantFuture])
        var result: [HistoryPoint] = []
        for i in 0..<(boundaries.count - 1) {
            let lo = boundaries[i], hi = boundaries[i + 1]
            result += crInterp(seg.filter { $0.date >= lo && $0.date < hi })
        }
        return result
    }

    var body: some View {
        Chart {
            // Single loop keeps Chart domain intact; five series uses different keys
            // pre/post reset so the two segments aren't visually connected
            ForEach(Array(segments(points, gap: 2100).enumerated()), id: \.offset) { idx, seg in
                ForEach(interpSeg(seg)) { p in
                    if let v = p.five {
                        LineMark(x: .value("t", p.date), y: .value("%", v),
                                 series: .value("s", "five-\(idx)-\(fiveWindowIdx(p.date))"))
                            .foregroundStyle(Theme.claude)
                            .interpolationMethod(.linear)
                            .lineStyle(StrokeStyle(lineWidth: 1.2))
                    }
                    if let v = p.seven {
                        LineMark(x: .value("t", p.date), y: .value("%", v),
                                 series: .value("s", "seven-\(idx)"))
                            .foregroundStyle(Theme.weekly)
                            .interpolationMethod(.linear)
                            .lineStyle(StrokeStyle(lineWidth: 1.2, dash: [5, 3]))
                    }
                }
            }
            ForEach(Array(fiveResets.enumerated()), id: \.offset) { _, reset in
                RuleMark(x: .value("5h Reset", reset))
                    .foregroundStyle(Theme.claude.opacity(0.30))  // #U8: was 0.22
                    .lineStyle(StrokeStyle(lineWidth: 1))
                PointMark(x: .value("t", reset), y: .value("%", domain.upperBound))
                    .opacity(0)
                    .annotation(position: .bottom, alignment: .center) {
                        Text(reset, format: .dateTime.hour(.defaultDigits(amPM: .omitted)).minute())
                            .font(.system(size: 8))
                            .foregroundStyle(Theme.claude.opacity(0.7))
                    }
            }
            if let reset = lastSevenReset {
                // #10a: 7d reset uses weeklyColor, not claudeColor
                RuleMark(x: .value("7d Reset", reset))
                    .foregroundStyle(Theme.weekly.opacity(0.30))  // #U8: was 0.22
                    .lineStyle(StrokeStyle(lineWidth: 1))
                PointMark(x: .value("t", reset), y: .value("%", domain.upperBound))
                    .opacity(0)
                    .annotation(position: .bottom, alignment: .center) {
                        Text(reset, format: .dateTime.hour(.defaultDigits(amPM: .omitted)).minute())
                            .font(.system(size: 8))
                            .foregroundStyle(Theme.weekly.opacity(0.7))
                    }
            }
        }
        .chartYScale(domain: domain)
        .chartYAxis {
            AxisMarks(values: [0, topLabel / 2, topLabel]) { v in
                AxisGridLine().foregroundStyle(Color.secondary.opacity(0.2))
                AxisValueLabel { Text("\(v.as(Int.self) ?? 0)%").font(.system(size: 9)) }
            }
        }
        .chartXAxis {
            // 6-hour stride left an 8-hour chart with a single label, which gives no sense of
            // where you are in the window.
            AxisMarks(values: .stride(by: .hour, count: 3)) { value in
                AxisGridLine().foregroundStyle(Color.secondary.opacity(0.2))
                if let date = value.as(Date.self) {
                    AxisValueLabel {
                        Text(date, format: .dateTime.hour())
                            .font(.system(size: 9))
                            .foregroundStyle(Color.secondary)
                    }
                }
            }
        }
        .chartLegend(.hidden)
        .accessibilityHidden(true)  // #U2: trend chart is decorative; numbers are read by UsageColumn
    }
}

// Solid line for 5h, dashed for weekly — mirrors the chart's own line styles so the legend
// works without relying on color alone.
struct ChartLegend: View {
    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 4) {
                RoundedRectangle(cornerRadius: 1).fill(Theme.claude).frame(width: 14, height: 2)
                Text("5 小時").font(.caption2).foregroundStyle(.secondary)
            }
            HStack(spacing: 4) {
                HStack(spacing: 2) {
                    RoundedRectangle(cornerRadius: 1).fill(Theme.weekly).frame(width: 5, height: 2)
                    RoundedRectangle(cornerRadius: 1).fill(Theme.weekly).frame(width: 5, height: 2)
                }
                Text("每週").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .accessibilityHidden(true)
    }
}

// Window boundaries derived from the current reset time, used to draw reset markers.
enum ResetMarkers {
    static func fiveResets(before resetAt: Date?, since windowStart: Date) -> [Date] {
        guard let resetAt else { return [] }
        var resets: [Date] = []
        var t = resetAt.addingTimeInterval(-5 * 3600)  // most recent past reset
        while t >= windowStart {
            resets.append(t)
            t = t.addingTimeInterval(-5 * 3600)
        }
        return resets.sorted()
    }

    static func lastSevenReset(before resetAt: Date?, since windowStart: Date) -> Date? {
        guard let resetAt else { return nil }
        let last = resetAt.addingTimeInterval(-7 * 24 * 3600)
        return last >= windowStart ? last : nil
    }
}
