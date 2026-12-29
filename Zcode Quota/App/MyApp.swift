import Sparkle
import SwiftUI
import UserNotifications

/// Menu bar only app: no regular windows (not shown in the Dock via
/// `INFOPLIST_KEY_LSUIElement`), plus the standard Settings window.
@main
struct ZcodeQuotaApp: App {
    @State private var model: QuotaViewModel
    @State private var settingsStore: SettingsStore
    @State private var taskMonitor: TaskMonitor
    /// Owns Sparkle's update scheduler for the app's lifetime; releasing it
    /// would stop every future update check (hence @State on the App).
    @State private var updaterController: SPUStandardUpdaterController
    /// KVO bridge for the Settings ▸ Updates section; app-lifetime like the
    /// objects above (its KVO tokens strong-capture it by design).
    @State private var updaterState: UpdaterState

    init() {
        let settings = SettingsStore()
        let monitor = TaskMonitor(settings: settings)
        let model = QuotaViewModel(settings: settings)
        // Registered once; banners show while the menu bar app runs. Harmless
        // under the test host (no permission prompt is involved).
        UNUserNotificationCenter.current().delegate = NotificationDelegate.shared
        // As a test host the app must not touch the Keychain, and must not
        // poll the real task database: each rebuild loses the previous
        // binary's ACL grant, so the launch-time fetch (start() ->
        // resolveTokens) would pop a SecurityAgent dialog and hang the test
        // runner. Constructing the view model and monitor is
        // side-effect-free; only start() fetches/polls. The same guard also
        // keeps Sparkle's scheduler unstarted there: an unstarted updater
        // never contacts the feed, so tests stay offline and deterministic
        // (bridging its state is still safe — KVO just never fires).
        let isTestHost = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        let updaterController = SPUStandardUpdaterController(
            startingUpdater: !isTestHost,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )
        let updaterState = UpdaterState(updater: updaterController.updater)
        if !isTestHost {
            model.start()
            monitor.start()
        }
        _model = State(initialValue: model)
        _settingsStore = State(initialValue: settings)
        _taskMonitor = State(initialValue: monitor)
        _updaterController = State(initialValue: updaterController)
        _updaterState = State(initialValue: updaterState)
    }

    var body: some Scene {
        MenuBarExtra {
            QuotaMenuContent(model: model, settings: settingsStore, taskMonitor: taskMonitor)
        } label: {
            QuotaMenuBarLabel(model: model, settings: settingsStore, taskMonitor: taskMonitor)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView(store: settingsStore, updater: updaterState)
        }
    }
}
