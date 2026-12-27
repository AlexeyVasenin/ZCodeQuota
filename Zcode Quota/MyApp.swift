import SwiftUI
import UserNotifications

/// Menu bar only app: no regular windows (not shown in the Dock via
/// `INFOPLIST_KEY_LSUIElement`), plus the standard Settings window.
@main
struct ZcodeQuotaApp: App {
    @State private var model: QuotaViewModel
    @State private var settingsStore: SettingsStore
    @State private var taskMonitor: TaskMonitor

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
        // side-effect-free; only start() fetches/polls.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            model.start()
            monitor.start()
        }
        _model = State(initialValue: model)
        _settingsStore = State(initialValue: settings)
        _taskMonitor = State(initialValue: monitor)
    }

    var body: some Scene {
        MenuBarExtra {
            QuotaMenuContent(model: model, settings: settingsStore, taskMonitor: taskMonitor)
        } label: {
            QuotaMenuBarLabel(model: model, settings: settingsStore, taskMonitor: taskMonitor)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView(store: settingsStore)
        }
    }
}
