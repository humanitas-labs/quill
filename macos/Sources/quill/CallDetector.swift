import AppKit
import CoreGraphics
import Foundation

/// Watches for active meeting apps / call windows and asks the app to start
/// or stop recording. Detection is intentionally conservative: native apps
/// only count when a meeting-like window is present, and browsers only when
/// the window title matches Meet / Teams / Zoom web.
@MainActor
final class CallDetector {
    struct Snapshot: Equatable {
        let inCall: Bool
        let reason: String
    }

    var onChange: ((Snapshot) -> Void)?

    private var timer: Timer?
    private var lastEmitted: Snapshot?
    private var pendingStart: Date?
    private var pendingStop: Date?

    private let startDebounce: TimeInterval
    private let stopDebounce: TimeInterval
    private let pollInterval: TimeInterval

    /// Bundle IDs that may host a call. Presence alone is not enough — we
    /// also require a meeting-like window title (see `meetingTitleHints`).
    private let watchedBundleIDs: Set<String>

    /// Substrings matched case-insensitively against window titles.
    private let meetingTitleHints: [String]

    init(
        startDebounce: TimeInterval = 3,
        stopDebounce: TimeInterval = 20,
        pollInterval: TimeInterval = 2,
        watchedBundleIDs: Set<String> = CallDetector.defaultBundleIDs,
        meetingTitleHints: [String] = CallDetector.defaultTitleHints
    ) {
        self.startDebounce = startDebounce
        self.stopDebounce = stopDebounce
        self.pollInterval = pollInterval
        self.watchedBundleIDs = watchedBundleIDs
        self.meetingTitleHints = meetingTitleHints
    }

    static let defaultBundleIDs: Set<String> = [
        "us.zoom.xos",
        "com.microsoft.teams",
        "com.microsoft.teams2",
        "com.apple.FaceTime",
        "com.apple.ContinuityCaptureAgent",
        "com.hnc.Discord",
        "com.discord.Discord",
        "com.tinyspeck.slackmacgap",
        "Cisco-Systems.Spark",
        "com.webex.meetingmanager",
        "com.webex.Webex",
        "com.google.Chrome",
        "com.google.Chrome.canary",
        "company.thebrowser.Browser", // Arc
        "com.brave.Browser",
        "com.microsoft.edgemac",
        "com.vivaldi.Vivaldi",
        "org.mozilla.firefox",
        "com.apple.Safari",
        "com.operasoftware.Opera",
    ]

    static let defaultTitleHints: [String] = [
        "zoom meeting",
        "zoom webinar",
        "meet - ",
        "meet – ",
        "meet.google.com",
        "| microsoft teams",
        "microsoft teams call",
        "microsoft teams meeting",
        "huddle",
        "webex meeting",
        "cisco webex",
        "voice connected", // Discord
    ]

    func start() {
        stop()
        // Window titles are gated behind Screen Recording: without the grant,
        // `kCGWindowName` is nil for every window and detection would silently
        // never fire. Ask once, so macOS prompts instead of failing quietly.
        if !CGPreflightScreenCaptureAccess() {
            CGRequestScreenCaptureAccess()
        }
        let t = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        // Fire soon so joining a call doesn't wait a full interval.
        t.fire()
        timer = t
        FileHandle.standardError.write(Data(
            "auto-record on · watching meeting apps/windows\n".utf8
        ))
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        pendingStart = nil
        pendingStop = nil
    }

    // MARK: -

    private func tick() {
        let raw = probe()
        let now = Date()

        if raw.inCall {
            pendingStop = nil
            if lastEmitted?.inCall == true { return }
            if pendingStart == nil { pendingStart = now }
            if let start = pendingStart, now.timeIntervalSince(start) >= startDebounce {
                emit(raw)
                pendingStart = nil
            }
        } else {
            pendingStart = nil
            if lastEmitted?.inCall != true { return }
            if pendingStop == nil { pendingStop = now }
            if let stop = pendingStop, now.timeIntervalSince(stop) >= stopDebounce {
                emit(raw)
                pendingStop = nil
            }
        }
    }

    private func emit(_ snapshot: Snapshot) {
        lastEmitted = snapshot
        onChange?(snapshot)
    }

    private func probe() -> Snapshot {
        let apps = NSWorkspace.shared.runningApplications
            .filter { !$0.isTerminated }
            .filter { app in
                guard let bid = app.bundleIdentifier else { return false }
                return watchedBundleIDs.contains(bid)
            }

        guard !apps.isEmpty else {
            return Snapshot(inCall: false, reason: "no meeting apps")
        }

        let titles = windowTitles()
        for app in apps {
            let name = app.localizedName ?? app.bundleIdentifier ?? "app"
            let bid = app.bundleIdentifier ?? ""

            // FaceTime: any running process is usually a live call.
            if bid == "com.apple.FaceTime" {
                return Snapshot(inCall: true, reason: "FaceTime")
            }

            // Zoom / Teams / Discord / Slack / Webex: require a meeting-ish window.
            let appTitles = titles.filter { $0.ownerPID == app.processIdentifier }
            if let hit = appTitles.first(where: { titleMatches($0.title) }) {
                return Snapshot(inCall: true, reason: "\(name): \(hit.title)")
            }

            // Zoom often keeps a "Zoom Meeting" window; also accept Zoom's
            // floating meeting toolbar windows by app name + any non-empty
            // meeting hint in any owned window.
            if bid == "us.zoom.xos" {
                if appTitles.contains(where: {
                    let t = $0.title.lowercased()
                    return t.contains("zoom") && (t.contains("meeting") || t.contains("webinar"))
                }) {
                    return Snapshot(inCall: true, reason: "Zoom meeting window")
                }
            }
        }

        return Snapshot(inCall: false, reason: "meeting apps idle")
    }

    private func titleMatches(_ title: String) -> Bool {
        let lower = title.lowercased()
        return meetingTitleHints.contains { lower.contains($0) }
    }

    private struct WindowInfo {
        let ownerPID: pid_t
        let title: String
    }

    private func windowTitles() -> [WindowInfo] {
        // Every window, not just visible ones: `.optionOnScreenOnly` drops windows
        // that are minimized, on another Space, or hidden behind a fullscreen app.
        // Users switch away from the call window all the time, which made the probe
        // see nothing for `stopDebounce` seconds and stop recording mid-call.
        let options = CGWindowListOption(arrayLiteral: .excludeDesktopElements)
        guard let info = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        return info.compactMap { entry in
            guard
                let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
                let title = entry[kCGWindowName as String] as? String,
                !title.isEmpty
            else { return nil }
            return WindowInfo(ownerPID: pid, title: title)
        }
    }
}
