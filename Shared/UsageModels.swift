import Foundation

// Usage data as read back out of the shared App Group container. Lives in Shared/ because
// both the widget and the app's main window render the same numbers and the same chart.

struct HistoryPoint: Identifiable {
    var id: Double { ts }
    let ts: Double
    let date: Date
    let five: Double?
    let seven: Double?

    // Built from the in-memory representation UsageServer keeps, so the app can render the
    // chart without round-tripping through history.json.
    init?(dict: [String: Any]) {
        guard let ts = dict["ts"] as? Double else { return nil }
        self.init(ts: ts,
                  date: Date(timeIntervalSince1970: ts / 1000),
                  five: dict["five"] as? Double,
                  seven: dict["seven"] as? Double)
    }

    init(ts: Double, date: Date, five: Double?, seven: Double?) {
        self.ts = ts
        self.date = date
        self.five = five
        self.seven = seven
    }
}

struct UsageWindow {
    let percent: Double
    let resetAt: Date?
}

struct UsageData {
    let claudeFive: UsageWindow?
    let claudeSeven: UsageWindow?
    let fetchedAt: Date?
    let history: [HistoryPoint]
    // usage.json exists, i.e. the app has published at least once. Absent means the app has
    // never run, which is the one case worth telling the user how to fix.
    let hasPublishedData: Bool

    var hasData: Bool { hasPublishedData && fetchedAt != nil }

    static let empty = UsageData(claudeFive: nil, claudeSeven: nil,
                                 fetchedAt: nil, history: [], hasPublishedData: false)
    static let placeholder = UsageData(
        claudeFive: UsageWindow(percent: 42, resetAt: Date().addingTimeInterval(9000)),
        claudeSeven: UsageWindow(percent: 18, resetAt: Date().addingTimeInterval(3600 * 72)),
        fetchedAt: Date(),
        history: stride(from: -120.0, through: 0, by: 2).map { offset in
            HistoryPoint(ts: Date().addingTimeInterval(offset * 60).timeIntervalSince1970 * 1000,
                         date: Date().addingTimeInterval(offset * 60),
                         five: max(0, 42 + Double.random(in: -8...8)),
                         seven: max(0, 18 + Double.random(in: -4...4)))
        },
        hasPublishedData: true
    )

    static func fetch() async -> UsageData {
        // Read directly from the shared App Group container (no HTTP server).
        let usage = SharedStore.usageURL.flatMap   { try? Data(contentsOf: $0) }
        let hist  = SharedStore.historyURL.flatMap { try? Data(contentsOf: $0) }

        let parsed = parseUsage(usage)
        return UsageData(
            claudeFive:       parsed.0,
            claudeSeven:      parsed.1,
            fetchedAt:        parsed.2,
            history:          parseHistory(hist),
            hasPublishedData: usage != nil
        )
    }

    private static func parseUsage(_ data: Data?) -> (UsageWindow?, UsageWindow?, Date?) {
        guard let data,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let claude = json["claude"] as? [String: Any]
        else { return (nil, nil, nil) }

        func num(_ dict: [String: Any], _ key: String) -> Double? {
            (dict[key] as? NSNumber)?.doubleValue
        }
        func window(_ key: String) -> UsageWindow? {
            guard let w = claude[key] as? [String: Any], let pct = num(w, "used") else { return nil }
            let reset = num(w, "resetAt").map { Date(timeIntervalSince1970: $0 / 1000) }
            return UsageWindow(percent: pct, resetAt: reset)
        }
        let fetchedAt = num(claude, "fetchedAt").map { Date(timeIntervalSince1970: $0 / 1000) }
        return (window("five"), window("seven"), fetchedAt)
    }

    private static func parseHistory(_ data: Data?) -> [HistoryPoint] {
        guard let data,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let points = json["points"] as? [[String: Any]]
        else { return [] }
        return points.compactMap { p in
            guard let ts = (p["ts"] as? NSNumber)?.doubleValue else { return nil }
            return HistoryPoint(
                ts: ts,
                date: Date(timeIntervalSince1970: ts / 1000),
                five:  (p["five"]  as? NSNumber)?.doubleValue,
                seven: (p["seven"] as? NSNumber)?.doubleValue
            )
        }
    }
}

// The cache only refreshes while Claude Code is running, so "not updated recently" usually
// means the user simply hasn't used Claude — and that is exactly when the number is most
// trustworthy, because nothing has been consuming quota. A 30-minute threshold therefore
// flagged accurate data as suspect almost every time. 4 h is long enough that a warning
// means something (the figure could plausibly have moved, e.g. usage from another machine).
func isStale(_ fetchedAt: Date?) -> Bool {
    guard let t = fetchedAt else { return false }
    return -t.timeIntervalSinceNow > 4 * 3600
}
