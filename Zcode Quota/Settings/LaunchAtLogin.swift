import Foundation
import ServiceManagement

/// Errors from registering/unregistering the login item.
nonisolated enum LaunchAtLoginError: Error, Equatable {
    case failed(String)
}

/// Thin wrapper over `SMAppService` for the main app's launch-at-login item.
nonisolated enum LaunchAtLogin {
    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    // register() is synchronous-throws in this SDK; unregister() is async-throws — do not "fix" the missing await.
    static func setEnabled(_ enabled: Bool) async throws {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try await SMAppService.mainApp.unregister()
            }
        } catch {
            throw LaunchAtLoginError.failed(error.localizedDescription)
        }
    }
}
