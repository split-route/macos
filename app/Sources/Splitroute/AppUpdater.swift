import AppKit
import Foundation

/// App updates (`AppUpdate`, `UpdateInstaller`): checks GitHub for a newer release, downloads and stages it, and installs it
/// when the person asks. Its own observable object, not `AppModel`'s: a download reports its progress many times a second,
/// and only the views that show it (Settings > Application, the menu bar panel) should redraw.
@MainActor
final class AppUpdater: ObservableObject {
    /// A newer release of the app than this one, once a check found it; and the state of a check the user asked for.
    @Published private(set) var newerRelease: AppUpdate.Release?
    @Published private(set) var checkingUpdate = false
    @Published private(set) var updateCheckNote: String?
    /// The update's download: a fraction or the reason it failed; nil when none is running. `stagedUpdate` is the version
    /// downloaded, checked and waiting to be installed. `confirmingInstall` asks the Application page to confirm installing it.
    @Published private(set) var updateDownload: Fetch.DownloadState?
    @Published private(set) var stagedUpdate: String?
    @Published var confirmingInstall = false
    /// The first check after launch is the "update on open" one; a failed check waits an hour.
    private var updateOpenHandled = false
    private var updateAttempt: Date?

    init() { restore() }

    /// Once at launch, then once a day while the app runs, if the setting is on; a failed check waits an hour. Never says
    /// anything on failure.
    func checkForUpdateIfDue() async {
        guard Prefs.bool(Prefs.autoCheckUpdates, true), !checkingUpdate else { return }
        if !updateOpenHandled {
            updateOpenHandled = true
            await checkForUpdate(manual: false)
            return
        }
        let last = UserDefaults.standard.object(forKey: "updateCheckedAt") as? Date
        if let last, Date().timeIntervalSince(last) < 24 * 3600 { return }
        if let t = updateAttempt, Date().timeIntervalSince(t) < 3600 { return }
        await checkForUpdate(manual: false)
    }

    /// Asks GitHub for the latest release. A manual check says what it found, including "up to date" and failures.
    func checkForUpdate(manual: Bool) async {
        #if DEBUG
        if ProcessInfo.processInfo.environment["SPLITROUTE_FAKE_UPDATE"] != nil { return } // keep the fake: a real check would clear it
        #endif
        guard !checkingUpdate else { return }
        checkingUpdate = true
        updateAttempt = Date()
        if manual { updateCheckNote = nil }
        defer { checkingUpdate = false }
        do {
            let r = try await AppUpdate.fetchLatest()
            UserDefaults.standard.set(Date(), forKey: "updateCheckedAt")
            let newer = AppUpdate.isNewer(r.version, than: AppModel.appVersion)
            newerRelease = newer ? r : nil
            rememberRelease(newerRelease)
            if manual { updateCheckNote = newer ? nil : (AppModel.appVersion == "dev" ? "This is a development build." : "Splitroute is up to date.") }
            // Automatic download, only after an automatic check, and never over what can't be installed anyway.
            if newer, !manual, Prefs.bool(Prefs.autoDownloadUpdates, true), UpdateInstaller.blockedReason() == nil { await downloadUpdate() }
        } catch {
            if manual { updateCheckNote = "Couldn't check: \(error.localizedDescription)" }
        }
    }

    // MARK: Downloading and installing an update

    private static let foundKey = "foundRelease"

    private func rememberRelease(_ r: AppUpdate.Release?) {
        UserDefaults.standard.set(r.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.foundKey)
    }

    /// At launch: what an earlier run found or staged is still true only if it is newer than this version.
    private func restore() {
        if let d = UserDefaults.standard.data(forKey: Self.foundKey), let r = try? JSONDecoder().decode(AppUpdate.Release.self, from: d),
           AppUpdate.isNewer(r.version, than: AppModel.appVersion) { newerRelease = r } else { rememberRelease(nil) }
        stagedUpdate = UpdateInstaller.ready(current: AppModel.appVersion)
        #if DEBUG
        // SPLITROUTE_FAKE_UPDATE=9.9.9 shows an update as found (and SPLITROUTE_FAKE_STAGED=1 as downloaded), to see the screens.
        if let v = ProcessInfo.processInfo.environment["SPLITROUTE_FAKE_UPDATE"] {
            let base = "https://github.com/split-route/macos/releases/download/v\(v)/\(AppUpdate.zipName(v))"
            newerRelease = AppUpdate.Release(version: v, page: AppUpdate.releasesPage, zip: URL(string: base), zipSHA256: URL(string: base + ".sha256"))
            if ProcessInfo.processInfo.environment["SPLITROUTE_FAKE_STAGED"] != nil { stagedUpdate = v }
        }
        #endif
    }

    /// Turning checks off forgets what was found.
    func forgetRelease() {
        newerRelease = nil
        rememberRelease(nil)
    }

    var updateBlockedReason: String? { UpdateInstaller.blockedReason() }

    func downloadUpdate() async {
        guard let r = newerRelease, stagedUpdate != r.version else { return }
        if case .running? = updateDownload { return }
        updateDownload = .running(nil)
        do {
            _ = try await UpdateInstaller.download(r) { [weak self] p in Task { @MainActor in
                if case .running? = self?.updateDownload { self?.updateDownload = .running(p) }
            } }
            updateDownload = nil
            stagedUpdate = r.version
        } catch {
            updateDownload = .failed(error.localizedDescription)
        }
    }

    /// Starts the swap and quits. The service keeps running through it and the new app restarts it if it is older.
    func installUpdate() {
        guard let v = stagedUpdate else { return }
        do {
            try UpdateInstaller.install(version: v, current: AppModel.appVersion)
            NSApp.terminate(nil)
        } catch {
            updateDownload = .failed(error.localizedDescription)
        }
    }
}
