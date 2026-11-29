import AppKit
import Foundation
import UserNotifications

// What the app does by itself: update subscriptions on a schedule, connect when asked to ("Always on"), disconnect when
// the Mac sleeps, and let old test results expire. It runs only while the app does: a quit app updates and connects nothing.

extension AppModel {
    // MARK: Always on, sleep

    /// Hooks the Mac's sleep and wake. Called once.
    func startAutomation() {
        guard !automationStarted else { return }
        automationStarted = true
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.willSleep() }
        }
        nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.didWake() }
        }
        startNetworkWatch()
    }

    /// With the kill switch on, the service blocks all traffic that isn't the VPN's the moment the VPN is off, so a
    /// disconnect on sleep would leave the Mac with no network on wake. The kill switch wins and sleep keeps the VPN.
    var sleepDisconnectApplies: Bool { Prefs.bool(Prefs.disconnectOnSleep, false) && !killSwitchOn }

    private func willSleep() async {
        guard sleepDisconnectApplies, vpnOn, !sleepSuspended, let link else { return }
        sleepSuspended = true
        link.suspended = true // the saved switch stays on: the snapshot says off until the Mac wakes
        testResults = [:]
        pingRank = [:]
        await changed()
        if Prefs.bool(Prefs.showDisconnectMessage, false) { Self.notify("Disconnected", "Splitroute disconnected because your Mac went to sleep.") }
    }

    private func didWake() async {
        if sleepSuspended {
            sleepSuspended = false
            link?.suspended = false
            await changed()
        }
        await connectIfAlwaysOn()
    }

    /// "Always on": a switch that is off comes back on at launch and on wake. It never retries a server that failed
    /// (a wrong password would lock the account): a failed server stays failed until the user acts.
    func connectIfAlwaysOn() async {
        guard Prefs.bool(Prefs.alwaysOn, false), !vpnOn, !tunnels.isEmpty, connError == nil else { return }
        await setVPN(true, automatic: true)
    }

    func setAlwaysOn(_ on: Bool) async {
        UserDefaults.standard.set(on, forKey: Prefs.alwaysOn)
        if on { await connectIfAlwaysOn() }
    }

    /// Asks for permission to post when the message is turned on.
    func setShowDisconnectMessage(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: Prefs.showDisconnectMessage)
        if on { UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { _, _ in } }
    }

    private static func notify(_ title: String, _ body: String) {
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }

    // MARK: The schedule

    /// One pass of the poll, once the service answers and the settings are loaded.
    func runAutomation() async {
        startAutomation()
        if !alwaysOnHandled {
            alwaysOnHandled = true
            await connectIfAlwaysOn()
        }
        await updateDueSubscriptions()
        await locateDueServers()
        await updater.checkForUpdateIfDue()
    }

    var subscriptionInterval: TimeInterval { TimeInterval(Prefs.int(Prefs.subsIntervalHours, 24)) * 3600 }

    /// Updates subscriptions that are due: the first pass after launch when "Update on open" is on, and any whose last
    /// good update is older than the interval when the schedule is on. A failed one waits before it is tried again, so a
    /// dead address isn't fetched every poll. The update itself never drops a server a list or the selection needs.
    private func updateDueSubscriptions() async {
        let onOpen = !subsOpenHandled && Prefs.bool(Prefs.subsUpdateOnOpen, false)
        subsOpenHandled = true
        let auto = Prefs.bool(Prefs.subsAutoUpdate, true)
        guard onOpen || auto, let subs = try? store?.subscriptions(), !subs.isEmpty else { return }
        let every = subscriptionInterval
        let now = Date()
        for s in subs where !updatingGroups.contains(s.name) {
            let overdue = Store.parse(s.updatedAt).map { now.timeIntervalSince($0) >= every } ?? true
            guard onOpen || overdue else { continue }
            if let t = subsAttempt[s.id], now.timeIntervalSince(t) < min(every, 900) { continue }
            subsAttempt[s.id] = now
            await updateGroup(s.name)
        }
    }
}
