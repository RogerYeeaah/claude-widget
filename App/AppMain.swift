import SwiftUI
import ServiceManagement

// MARK: - AppDelegate

class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        NSApp.setActivationPolicy(.accessory)
        return false
    }
    func applicationWillTerminate(_ notification: Notification) {
        UsageServer.shared.flush()
    }
}

// MARK: - Updater

@Observable
final class Updater {
    enum State { case idle, checking, upToDate, available(Int) }
    var state: State = .idle

    private var repoPathCache: String?
    private var repoPathLoaded = false

    var repoPath: String? {
        if !repoPathLoaded {
            repoPathLoaded = true
            repoPathCache = (try? String(contentsOfFile: NSHomeDirectory() + "/.claude/widget-repo-path", encoding: .utf8))
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        }
        return repoPathCache
    }

    var hasUpdate: Bool {
        if case .available = state { return true }
        return false
    }

    init() {
        // #21b: Auto-check 5 seconds after launch
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            self?.check()
        }
    }

    func check() {
        if case .checking = state { return }
        guard let repo = repoPath else { state = .idle; return }
        state = .checking

        // #7: Revert to .idle if git fetch blocks for more than 30 seconds
        let timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard let self, case .checking = self.state else { return }
            self.state = .idle
        }

        Task.detached(priority: .userInitiated) { [weak self] in
            gitRun(repo, ["fetch", "origin", "--quiet"])
            timeoutTask.cancel()
            let head   = gitOut(repo, ["rev-parse", "HEAD"])
            let remote = gitOut(repo, ["rev-parse", "origin/main"])
            let n: Int? = (head != nil && head != remote)
                ? (Int(gitOut(repo, ["rev-list", "--count", "HEAD..origin/main"]) ?? "1") ?? 1)
                : nil
            await MainActor.run { [weak self] in
                guard let self else { return }
                guard let h = head, let r = remote else { self.state = .idle; return }
                // #9: n == 0 means local is ahead or equal — treat as up-to-date
                if h == r || n == 0 {
                    self.state = .upToDate
                    // #21a: Auto-clear "Already up to date" after 5 seconds
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .seconds(5))
                        guard let self, case .upToDate = self.state else { return }
                        self.state = .idle
                    }
                    return
                }
                self.state = .available(n ?? 1)
            }
        }
    }

    func installUpdate() {
        guard let repo = repoPath else { return }

        // Require explicit confirmation before pulling and executing remote code
        // (git pull + deploy.sh) — an update is arbitrary code execution on this machine.
        let alert = NSAlert()
        alert.messageText = "安裝更新？"
        alert.informativeText = "將從 origin/main 執行 git pull 並跑 deploy.sh 重新部署，完成後 app 會自動重啟。"
        alert.addButton(withTitle: "更新並重啟")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        // #10c: Escape single quotes to prevent shell injection, use unique tmp filename
        let safePath = repo.replacingOccurrences(of: "'", with: "'\\''")
        let tmpFile = NSTemporaryDirectory() + "claude-widget-update-\(arc4random()).sh"
        // Fixed log name: NSTemporaryDirectory() is the per-user (drwx------) temp dir, so
        // there is no world-writable-symlink concern to randomise away, and a stable path
        // means a failed update leaves a log you can actually find instead of one of N
        // random files. Each update overwrites the last.
        let logFile = NSTemporaryDirectory() + "claude-widget-update.log"
        let script = """
        #!/bin/bash
        # Delete this script on the way out, however it exits — otherwise every update
        # leaves another copy behind in the temp dir. The open fd keeps it readable.
        trap 'rm -f "$0"' EXIT
        # Wait for the old app to go away, but never forever: `until ! pgrep` spins at
        # 0.3 s intervals until reboot if terminate is ever blocked, and the user sees
        # nothing at all. After 30 s press on anyway — deploy.sh pkills it regardless.
        for _ in $(seq 100); do
          pgrep -xq ClaudeWidget || break
          sleep 0.3
        done
        cd '\(safePath)' && git pull && ./deploy.sh
        """
        try? script.write(toFile: tmpFile, atomically: true, encoding: .utf8)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-c", "chmod +x '\(tmpFile)' && nohup '\(tmpFile)' >'\(logFile)' 2>&1 &"]
        guard (try? p.run()) != nil else { return }
        p.waitUntilExit()
        NSApp.terminate(nil)
    }
}

// #17: Guard run() before waitUntilExit — avoids crash if git binary is missing
private func gitOut(_ repo: String, _ args: [String]) -> String? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    p.arguments = ["-C", repo] + args
    let pipe = Pipe()
    p.standardOutput = pipe
    // Discard stderr instead of piping it: an unread stderr Pipe deadlocks git
    // once it fills the ~64 KB buffer (e.g. fetch progress on a large repo).
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return nil }
    // Read to EOF *before* waitUntilExit: if git's stdout exceeds the pipe buffer,
    // git blocks on write while we'd block on wait — a classic pipe deadlock.
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(data: data, encoding: .utf8)?
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

private func gitRun(_ repo: String, _ args: [String]) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    p.arguments = ["-C", repo] + args
    // Discard output: piping stdout/stderr without reading deadlocks git once the buffer fills.
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return }
    p.waitUntilExit()
}

// MARK: - Refresher

// Usage only moved when Claude Code's Stop hook fired, so right after boot — or any time you
// simply wanted to know where you stood — there was no way to get a current number without
// starting a conversation. This runs the same hook script on demand.
@Observable
final class Refresher {
    private(set) var isRunning = false

    private static let scriptPath = NSHomeDirectory() + "/.claude/refresh-usage-cache.sh"

    // Installed by deploy.sh; absent if the app was launched without ever deploying.
    var isAvailable: Bool { FileManager.default.isExecutableFile(atPath: Self.scriptPath) }

    func refresh() {
        guard isAvailable, !isRunning else { return }
        isRunning = true
        let script = Self.scriptPath
        Task.detached(priority: .userInitiated) { [weak self] in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            // --force: the script throttles itself to one refresh per 10 min, which would make
            // a manual "refresh now" appear to do nothing at all.
            p.arguments = [script, "--force"]
            p.standardOutput = FileHandle.nullDevice
            p.standardError  = FileHandle.nullDevice
            if (try? p.run()) != nil { p.waitUntilExit() }
            // No success/failure state to report: the cache file watcher pushes the new numbers
            // on its own, and the header timestamp resetting to "0 秒前" is the confirmation.
            await MainActor.run { [weak self] in self?.isRunning = false }
        }
    }
}

// MARK: - App

@main
struct ClaudeUsageApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @State private var updater = Updater()
    @State private var refresher = Refresher()

    init() {
        UsageServer.shared.start()
    }

    var body: some Scene {
        // #8: Named scene — enables openWindow(id: "main") from MenuBarExtra.
        // Window, not WindowGroup: a group creates an additional window every time the URL is
        // delivered, so tapping the widget twice left two stacked copies on screen.
        Window("Claude 用量", id: "main") {
            ContentView(updater: updater, refresher: refresher)
                .onOpenURL { _ in
                    // #U3: widget tap (claudewidget://open) — surface the main window.
                    // SwiftUI opens a window for this group to deliver the URL if none exists.
                    NSApp.setActivationPolicy(.regular)
                    NSApp.activate(ignoringOtherApps: true)
                }
        }
        .windowResizability(.contentSize)

        MenuBarExtra {
            MenuContent(updater: updater, refresher: refresher)
        } label: {
            MenuBarLabel(updater: updater)
        }
        .menuBarExtraStyle(.menu)
    }
}

// The whole point of the app is knowing where your quota stands, so put the number where it
// is always visible rather than only on the desktop (where windows cover it) or behind a click.
private struct MenuBarLabel: View {
    let updater: Updater
    private var usage: UsageState { UsageState.shared }

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: updater.hasUpdate ? "arrow.up.circle" : "gauge.medium")
            if let five = usage.five {
                Text("\(Int(five.percent.rounded()))%")
            }
        }
    }
}

// MARK: - Menu

struct MenuContent: View {
    let updater: Updater
    let refresher: Refresher
    // #8: Use openWindow instead of NSApp.windows.first (which may grab wrong window)
    @Environment(\.openWindow) private var openWindow
    private var usage: UsageState { UsageState.shared }

    private var isChecking: Bool {
        if case .checking = updater.state { return true }
        return false
    }

    var body: some View {
        if let five = usage.five {
            Text("5 小時 \(Int(five.percent.rounded()))%"
                 + (usage.seven.map { "　每週 \(Int($0.percent.rounded()))%" } ?? ""))
                .foregroundStyle(.secondary)
        }

        Button(refresher.isRunning ? "更新中…" : "立即更新用量") { refresher.refresh() }
            .disabled(refresher.isRunning || !refresher.isAvailable)

        Divider()

        if case .upToDate = updater.state {
            Text("已是最新版本").foregroundStyle(.secondary)
        }
        if case .available(let n) = updater.state {
            Text("有 \(n) 個更新可用")
            Button("安裝更新並重啟") { updater.installUpdate() }
        }

        Button(isChecking ? "檢查中…" : "檢查更新") { updater.check() }
            .disabled(isChecking)

        Divider()

        Button("開啟視窗") {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            openWindow(id: "main")
        }

        Divider()

        Button("結束 ClaudeWidget") { NSApp.terminate(nil) }
    }
}

// MARK: - Main window

struct ContentView: View {
    let updater: Updater
    let refresher: Refresher
    @State private var isLoginItem = SMAppService.mainApp.status == .enabled
    @State private var showMouseLab = false
    @State private var showHelp = false
    @State private var loginItemError: String?

    // #6: UsageServer pushes into this on every cache rebuild — no polling, and no
    // queue.sync from the main thread.
    private var usage: UsageState { UsageState.shared }

    private var windowStart: Date { Date().addingTimeInterval(-8 * 3600) }
    private var chartPoints: [HistoryPoint] {
        usage.history.filter { $0.date >= windowStart }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            readouts
            chart
            if case .available(let n) = updater.state { updateBanner(n) }
            Divider()
            footer
            if MouseLabView.isAvailable {
                Divider()
                Button(action: { showMouseLab = true }) {
                    Label("開啟鍵鼠錄製面板", systemImage: "hand.tap")
                        .font(.caption)
                }
                .sheet(isPresented: $showMouseLab) { MouseLabView() }
            }
        }
        .padding(24)
        .frame(width: 400)
        .onAppear {
            updater.check()  // #21b: Check for updates whenever window opens
            MouseLabView.initializeOnStartup()
        }
        .onDisappear {
            NSApp.setActivationPolicy(.accessory)
        }
        // The toggle used to just silently flip back on failure, which reads as a broken app.
        // SMAppService.register() commonly needs approval in System Settings.
        .alert("無法設定開機自動啟動", isPresented: Binding(
            get: { loginItemError != nil },
            set: { if !$0 { loginItemError = nil } }
        )) {
            Button("開啟登入項目設定") {
                if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
                    NSWorkspace.shared.open(url)
                }
            }
            Button("好", role: .cancel) {}
        } message: {
            Text(loginItemError ?? "")
        }
    }

    // MARK: Sections

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "chart.bar.fill")
                .font(.system(size: 20))
                .foregroundStyle(Theme.claude)
            VStack(alignment: .leading, spacing: 1) {
                Text("Claude 用量").font(.headline)
                HStack(spacing: 5) {
                    Circle().fill(usage.ready ? Color.green : Color.orange).frame(width: 7, height: 7)
                    Text(usage.ready ? "已同步" : "等待 Claude Code 用量資料…")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button(action: { refresher.refresh() }) {
                if refresher.isRunning {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "arrow.clockwise")
                }
            }
            .disabled(refresher.isRunning || !refresher.isAvailable)
            .help(refresher.isAvailable ? "立即更新用量" : "找不到 ~/.claude/refresh-usage-cache.sh，請重新執行 deploy.sh")
        }
    }

    private var readouts: some View {
        HStack(alignment: .top, spacing: 20) {
            UsageColumn(label: "5 小時", window: usage.five)
            Divider()
            UsageColumn(label: "每週", window: usage.seven, tintColor: Theme.weekly)
        }
    }

    // Same chart the Large widget draws. The window was the one place you would open on
    // purpose, yet it was the one place with no history at all.
    @ViewBuilder private var chart: some View {
        VStack(alignment: .leading, spacing: 6) {
            ChartLegend()
            if chartPoints.count >= 3 {
                FullChart(points: chartPoints,
                          fiveResets: ResetMarkers.fiveResets(before: usage.five?.resetAt,
                                                              since: windowStart),
                          lastSevenReset: ResetMarkers.lastSevenReset(before: usage.seven?.resetAt,
                                                                      since: windowStart))
                    .frame(height: 130)
            } else {
                HStack {
                    Spacer()
                    Text("收集紀錄中…").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                }
                .frame(height: 130)
            }
        }
    }

    private func updateBanner(_ n: Int) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.up.circle.fill").foregroundStyle(.orange)
            Text("有 \(n) 個更新可用").font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button("更新") { updater.installUpdate() }.font(.caption)
        }
    }

    private var footer: some View {
        HStack {
            Toggle("開機自動啟動", isOn: $isLoginItem)
                .font(.caption)
                .onChange(of: isLoginItem) { _, newValue in
                    do {
                        if newValue { try SMAppService.mainApp.register() }
                        else        { try SMAppService.mainApp.unregister() }
                    } catch {
                        isLoginItem = !newValue
                        loginItemError = error.localizedDescription
                    }
                }
            Spacer()
            // Was a permanent line of setup instructions, which stops being useful the moment
            // you have added the widget once.
            Button(action: { showHelp = true }) {
                Image(systemName: "questionmark.circle")
            }
            .buttonStyle(.borderless)
            .help("如何加入桌面小工具")
            .popover(isPresented: $showHelp, arrowEdge: .bottom) {
                Text("右鍵點擊桌面 → 編輯小工具 → 加入 Claude 用量")
                    .font(.caption)
                    .padding(12)
                    .frame(width: 220)
            }
        }
    }
}
