import Cocoa
import UserNotifications
import os

// MARK: - UpdateChecker

/// Tells the user when a newer public release of WhichAP exists on GitHub.
///
/// Notify-only by design: nothing is downloaded or installed. Once a day the
/// app asks the GitHub Releases API for the latest release tag and compares
/// it with the running version. If it is newer, the dropdown gains an
/// "Update Available" item and (if the user has already allowed WhichAP
/// notifications) one macOS notification is posted per new version.
///
/// Two UserDefaults switches control it:
///  - `checkForUpdates` — the user's Preferences toggle (default on).
///  - `disableUpdateCheck` — an admin override for managed fleets where
///    updates arrive some other way (Jamf, etc.). When true the feature is
///    off entirely and its UI is hidden/disabled. Set it with
///    `defaults write com.grangerchurch.whichap disableUpdateCheck -bool true`
///    or a managed-preferences profile.
///
/// Network footprint: one small HTTPS GET to api.github.com per day. The
/// request carries no identifiers beyond a `WhichAP/<version>` User-Agent.
final class UpdateChecker {

    static let shared = UpdateChecker()

    // MARK: Notifications (in-app)

    /// Posted on the main thread whenever the "is an update available" answer
    /// may have changed (after a check, or when a setting flips).
    static let availabilityChanged = Notification.Name("UpdateAvailabilityChanged")
    /// Posted by Preferences when the user flips the toggle.
    static let settingChanged = Notification.Name("UpdateCheckSettingChanged")

    // MARK: Constants

    enum PrefKey {
        static let enabled         = "checkForUpdates"
        static let disabledByAdmin = "disableUpdateCheck"
        static let lastCheck       = "updateLastCheck"
        static let latestVersion   = "updateLatestVersion"
        static let notifiedVersion = "updateNotifiedVersion"
    }

    /// Identifier of the macOS notification, so a click on it can be routed
    /// to `openReleasesPage()` by the notification-center delegate.
    static let notificationIdentifier = "whichap.update-available"

    /// Where the user is sent to download. Fixed on purpose — nothing from the
    /// API response is ever opened.
    static let releasesPage = URL(string: "https://github.com/jpowl7/whichap/releases/latest")!

    private static let apiURL = URL(string: "https://api.github.com/repos/jpowl7/whichap/releases/latest")!

    /// How often a successful check is repeated.
    private static let checkInterval: TimeInterval = 24 * 60 * 60
    /// How often we ask "is a check due?". Also the retry cadence after a
    /// failed check (offline, GitHub unreachable, rate-limited).
    private static let tickInterval: TimeInterval = 60 * 60
    /// Delay after launch before the first check, so login-time launches
    /// don't race the network coming up.
    private static let launchDelay: TimeInterval = 60

    enum CheckResult {
        case upToDate(current: String)
        case updateAvailable(version: String)
        case failed
    }

    // MARK: State

    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.whichap", category: "UpdateChecker")
    private var tickTimer: Timer?
    private var isChecking = false
    /// True if any caller waiting on the in-flight check asked for it by hand.
    private var inFlightUserInitiated = false
    private var pendingCompletions: [(CheckResult) -> Void] = []

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    private init() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleSettingChanged),
            name: Self.settingChanged,
            object: nil
        )
    }

    // MARK: Public state

    var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    /// True when an admin has turned the feature off for this Mac. Read live
    /// each time so a setting written after launch is honored.
    var isDisabledByAdmin: Bool {
        UserDefaults.standard.bool(forKey: PrefKey.disabledByAdmin)
    }

    /// True when automatic daily checks should run.
    var isAutomaticCheckEnabled: Bool {
        !isDisabledByAdmin && UserDefaults.standard.bool(forKey: PrefKey.enabled)
    }

    /// The newer version, if the last check found one. Comes from the cached
    /// result, so it is correct immediately at launch and while offline, and
    /// clears itself once the user installs that version.
    var availableVersion: String? {
        guard !isDisabledByAdmin,
              let latest = UserDefaults.standard.string(forKey: PrefKey.latestVersion),
              Self.isVersion(latest, newerThan: currentVersion) else { return nil }
        return latest
    }

    // MARK: Lifecycle

    /// Call once at app launch.
    func start() {
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.launchDelay) { [weak self] in
            self?.checkIfDue()
        }
        let timer = Timer(timeInterval: Self.tickInterval, repeats: true) { [weak self] _ in
            self?.checkIfDue()
        }
        timer.tolerance = Self.tickInterval * 0.1
        RunLoop.main.add(timer, forMode: .common)
        tickTimer = timer
    }

    @objc private func handleSettingChanged() {
        NotificationCenter.default.post(name: Self.availabilityChanged, object: nil)
        checkIfDue()
    }

    private func checkIfDue() {
        guard isAutomaticCheckEnabled else { return }
        let last = UserDefaults.standard.double(forKey: PrefKey.lastCheck)
        let elapsed = Date().timeIntervalSince1970 - last
        // elapsed < 0 means the clock moved backwards; treat as due.
        guard last == 0 || elapsed >= Self.checkInterval || elapsed < 0 else { return }
        check(userInitiated: false)
    }

    // MARK: Checking

    /// Ask GitHub for the latest release. `completion` runs on the main thread.
    /// A user-initiated check runs even when the automatic toggle is off, but
    /// never when an admin has disabled the feature.
    func check(userInitiated: Bool, completion: ((CheckResult) -> Void)? = nil) {
        dispatchPrecondition(condition: .onQueue(.main))

        guard !isDisabledByAdmin else {
            completion?(.failed)
            return
        }
        if let completion { pendingCompletions.append(completion) }
        inFlightUserInitiated = inFlightUserInitiated || userInitiated
        guard !isChecking else { return }
        isChecking = true

        var request = URLRequest(url: Self.apiURL, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("WhichAP/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        session.dataTask(with: request) { [weak self] data, response, error in
            let latest = Self.latestVersion(data: data, response: response, error: error)
            DispatchQueue.main.async {
                self?.finishCheck(latest: latest)
            }
        }.resume()
    }

    /// Pulls a validated version string out of the API response, or nil on
    /// any failure. Pure function; safe off the main thread.
    private static func latestVersion(data: Data?, response: URLResponse?, error: Error?) -> String? {
        guard error == nil,
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              let data, !data.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String,
              (json["draft"] as? Bool) != true,
              (json["prerelease"] as? Bool) != true,
              let components = parseVersion(tag) else { return nil }
        return components.map(String.init).joined(separator: ".")
    }

    private func finishCheck(latest: String?) {
        isChecking = false
        let userInitiated = inFlightUserInitiated
        inFlightUserInitiated = false
        let completions = pendingCompletions
        pendingCompletions = []

        guard let latest else {
            logger.info("Update check failed; will retry on the next tick.")
            completions.forEach { $0(.failed) }
            return
        }

        let defaults = UserDefaults.standard
        defaults.set(Date().timeIntervalSince1970, forKey: PrefKey.lastCheck)
        defaults.set(latest, forKey: PrefKey.latestVersion)
        NotificationCenter.default.post(name: Self.availabilityChanged, object: nil)

        let result: CheckResult
        if Self.isVersion(latest, newerThan: currentVersion) {
            logger.info("Update available: \(latest, privacy: .public) (running \(self.currentVersion, privacy: .public))")
            result = .updateAvailable(version: latest)
            if userInitiated {
                // The caller shows the result directly; no banner needed later.
                defaults.set(latest, forKey: PrefKey.notifiedVersion)
            } else {
                postSystemNotificationOnce(for: latest)
            }
        } else {
            logger.debug("Up to date (latest \(latest, privacy: .public)).")
            result = .upToDate(current: currentVersion)
        }
        completions.forEach { $0(result) }
    }

    // MARK: macOS notification

    /// Posts one notification per new version, and only when the user has
    /// already granted WhichAP notification permission — this feature never
    /// triggers the permission prompt on its own.
    private func postSystemNotificationOnce(for version: String) {
        guard UserDefaults.standard.string(forKey: PrefKey.notifiedVersion) != version else { return }
        let current = currentVersion
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .authorized
                    || settings.authorizationStatus == .provisional else { return }
            let content = UNMutableNotificationContent()
            content.title = "WhichAP \(version) is available"
            content.body = "You have \(current). Click to open the download page."
            let request = UNNotificationRequest(
                identifier: Self.notificationIdentifier,
                content: content,
                trigger: nil
            )
            center.add(request) { error in
                if let error {
                    NSLog("WhichAP: update notification failed: \(error)")
                    return
                }
                DispatchQueue.main.async {
                    UserDefaults.standard.set(version, forKey: PrefKey.notifiedVersion)
                }
            }
        }
    }

    // MARK: Actions

    func openReleasesPage() {
        NSWorkspace.shared.open(Self.releasesPage)
    }

    // MARK: Version comparison

    /// Parses "v1.10.0" / "1.10" into numeric components. Returns nil unless
    /// the string is 1–4 dot-separated groups of plain ASCII digits, so an
    /// unexpected tag format can never be mistaken for an update.
    static func parseVersion(_ string: String) -> [Int]? {
        var text = Substring(string.trimmingCharacters(in: .whitespacesAndNewlines))
        if text.hasPrefix("v") || text.hasPrefix("V") { text = text.dropFirst() }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(parts.count) else { return nil }
        var components: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.count <= 6,
                  part.allSatisfy({ ("0"..."9").contains($0) }),
                  let number = Int(part) else { return nil }
            components.append(number)
        }
        return components
    }

    /// True when `candidate` is a strictly higher version than `baseline`.
    /// Missing trailing components count as zero ("1.10" == "1.10.0").
    /// Returns false if either string doesn't parse.
    static func isVersion(_ candidate: String, newerThan baseline: String) -> Bool {
        guard let lhs = parseVersion(candidate), let rhs = parseVersion(baseline) else { return false }
        for index in 0..<max(lhs.count, rhs.count) {
            let left = index < lhs.count ? lhs[index] : 0
            let right = index < rhs.count ? rhs[index] : 0
            if left != right { return left > right }
        }
        return false
    }
}
