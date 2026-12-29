import AppKit
import Foundation
import Observation

/// How the menu bar label identifies the two quota windows: letter
/// prefixes ("5h N% · W N%", the mono default) or the legacy colored
/// dots ("● N%" pairs in the user's stored colors).
enum MenuBarMarkerStyle: String, CaseIterable, Identifiable {
    /// Letter prefixes — the mono default.
    case letters
    /// Colored dots in the user's stored colors (legacy identity).
    case coloredDots

    var id: String { rawValue }

    /// Picker display name.
    var displayName: String {
        switch self {
        case .letters:
            "Letters"
        case .coloredDots:
            "Colored dots"
        }
    }
}

/// User-configurable app settings, persisted in `UserDefaults`.
///
/// `launchAtLoginEnabled` is the exception: its truth lives in
/// `SMAppService` (via `LaunchAtLogin`); the injected closures keep it
/// testable without touching the real login item.
@MainActor @Observable
final class SettingsStore {
    // MARK: - Keys and defaults

    private static let pollIntervalKey = "pollIntervalSeconds"
    private static let lowQuotaAlertsEnabledKey = "lowQuotaAlertsEnabled"
    private static let lowQuotaThresholdKey = "lowQuotaThresholdPercent"
    private static let resetAlertsEnabledKey = "resetAlertsEnabled"
    private static let showWeekKey = "showWeekInMenuBar"
    private static let showResetCountdownKey = "showResetCountdown"
    private static let showSessionCountKey = "showSessionCount"
    private static let menuBarMarkerStyleKey = "menuBarMarkerStyle"
    private static let fiveHourDotHexKey = "fiveHourDotHex"
    private static let weekDotHexKey = "weekDotHex"
    private static let adaptivePollingEnabledKey = "adaptivePollingEnabled"
    private static let fastPollLowThresholdKey = "fastPollLowThresholdPercent"
    private static let fastPollIntervalKey = "fastPollIntervalSeconds"
    private static let taskPollIntervalKey = "taskPollIntervalSeconds"
    private static let completedTasksLimitKey = "completedTasksLimit"

    static let defaultFiveHourDotHex = "#0A84FF"
    static let defaultWeekDotHex = "#30D158"

    private let defaults: UserDefaults
    private let launchAtLoginIsEnabled: () -> Bool
    private let launchAtLoginApply: (Bool) async throws -> Void

    // Backing storage (validation lives in the accessors).
    private var _pollIntervalSeconds: Int
    private var _lowQuotaThresholdPercent: Int
    private var _lowQuotaAlertsEnabled: Bool
    private var _resetAlertsEnabled: Bool
    private var _showWeekInMenuBar: Bool
    private var _showResetCountdown: Bool
    private var _showSessionCount: Bool
    private var _menuBarMarkerStyle: MenuBarMarkerStyle
    private var _fiveHourDotHex: String
    private var _weekDotHex: String
    private var _launchAtLoginEnabled: Bool
    private var _adaptivePollingEnabled: Bool
    private var _fastPollLowThresholdPercent: Int
    private var _fastPollIntervalSeconds: Int
    private var _taskPollIntervalSeconds: Int
    private var _completedTasksLimit: Int

    init(
        defaults: UserDefaults = .standard,
        launchAtLoginIsEnabled: @escaping () -> Bool = { LaunchAtLogin.isEnabled },
        launchAtLoginApply: @escaping (Bool) async throws -> Void = { try await LaunchAtLogin.setEnabled($0) }
    ) {
        self.defaults = defaults
        self.launchAtLoginIsEnabled = launchAtLoginIsEnabled
        self.launchAtLoginApply = launchAtLoginApply

        _pollIntervalSeconds = Self.clampInterval(
            (defaults.object(forKey: Self.pollIntervalKey) as? Int) ?? 60
        )
        _lowQuotaAlertsEnabled = (defaults.object(forKey: Self.lowQuotaAlertsEnabledKey) as? Bool) ?? false
        _lowQuotaThresholdPercent = Self.clampThreshold(
            (defaults.object(forKey: Self.lowQuotaThresholdKey) as? Int) ?? 20
        )
        _resetAlertsEnabled = (defaults.object(forKey: Self.resetAlertsEnabledKey) as? Bool) ?? false
        _showWeekInMenuBar = (defaults.object(forKey: Self.showWeekKey) as? Bool) ?? true
        _showResetCountdown = (defaults.object(forKey: Self.showResetCountdownKey) as? Bool) ?? true
        _showSessionCount = (defaults.object(forKey: Self.showSessionCountKey) as? Bool) ?? true
        _menuBarMarkerStyle = MenuBarMarkerStyle(
            rawValue: defaults.string(forKey: Self.menuBarMarkerStyleKey) ?? ""
        ) ?? .letters
        _fiveHourDotHex = Self.validHex(defaults.string(forKey: Self.fiveHourDotHexKey) ?? "")
            ?? Self.defaultFiveHourDotHex
        _weekDotHex = Self.validHex(defaults.string(forKey: Self.weekDotHexKey) ?? "")
            ?? Self.defaultWeekDotHex
        _launchAtLoginEnabled = launchAtLoginIsEnabled()
        _adaptivePollingEnabled = (defaults.object(forKey: Self.adaptivePollingEnabledKey) as? Bool) ?? true
        _fastPollLowThresholdPercent = Self.clampPercent(
            (defaults.object(forKey: Self.fastPollLowThresholdKey) as? Int) ?? 25
        )
        _fastPollIntervalSeconds = Self.clampInterval(
            (defaults.object(forKey: Self.fastPollIntervalKey) as? Int) ?? 30
        )
        _taskPollIntervalSeconds = Self.clampTaskInterval(
            (defaults.object(forKey: Self.taskPollIntervalKey) as? Int) ?? 3
        )
        _completedTasksLimit = Self.clampCompletedLimit(
            (defaults.object(forKey: Self.completedTasksLimitKey) as? Int) ?? 3
        )
    }

    // MARK: - Polling

    /// Quota poll interval in seconds, clamped to 10...3600 on set.
    var pollIntervalSeconds: Int {
        get { _pollIntervalSeconds }
        set {
            let clamped = Self.clampInterval(newValue)
            _pollIntervalSeconds = clamped
            defaults.set(clamped, forKey: Self.pollIntervalKey)
        }
    }

    /// Clamps an interval to the supported 10...3600 second range.
    static func clampInterval(_ seconds: Int) -> Int {
        min(max(seconds, 10), 3600)
    }

    // MARK: - Alerts

    var lowQuotaAlertsEnabled: Bool {
        get { _lowQuotaAlertsEnabled }
        set {
            _lowQuotaAlertsEnabled = newValue
            defaults.set(newValue, forKey: Self.lowQuotaAlertsEnabledKey)
        }
    }

    var resetAlertsEnabled: Bool {
        get { _resetAlertsEnabled }
        set {
            _resetAlertsEnabled = newValue
            defaults.set(newValue, forKey: Self.resetAlertsEnabledKey)
        }
    }

    /// Low-quota threshold percent, clamped to 1...90 on set.
    var lowQuotaThresholdPercent: Int {
        get { _lowQuotaThresholdPercent }
        set {
            let clamped = Self.clampThreshold(newValue)
            _lowQuotaThresholdPercent = clamped
            defaults.set(clamped, forKey: Self.lowQuotaThresholdKey)
        }
    }

    /// Clamps a threshold to the supported 1...90 percent range.
    static func clampThreshold(_ percent: Int) -> Int {
        min(max(percent, 1), 90)
    }

    // MARK: - Appearance

    var showWeekInMenuBar: Bool {
        get { _showWeekInMenuBar }
        set {
            _showWeekInMenuBar = newValue
            defaults.set(newValue, forKey: Self.showWeekKey)
        }
    }

    /// Whether the 5-hour reset countdown (⏱ H:MM) appears in the label.
    var showResetCountdown: Bool {
        get { _showResetCountdown }
        set {
            _showResetCountdown = newValue
            defaults.set(newValue, forKey: Self.showResetCountdownKey)
        }
    }

    /// Whether the active-session count prefixes the ▶ indicator.
    var showSessionCount: Bool {
        get { _showSessionCount }
        set {
            _showSessionCount = newValue
            defaults.set(newValue, forKey: Self.showSessionCountKey)
        }
    }

    /// Which quota-marker style the menu bar label uses; letters is the
    /// mono default, colored dots the opt-in legacy identity.
    var menuBarMarkerStyle: MenuBarMarkerStyle {
        get { _menuBarMarkerStyle }
        set {
            _menuBarMarkerStyle = newValue
            defaults.set(newValue.rawValue, forKey: Self.menuBarMarkerStyleKey)
        }
    }

    var fiveHourDotHex: String {
        get { _fiveHourDotHex }
        set {
            let normalized = Self.validHex(newValue) ?? Self.defaultFiveHourDotHex
            _fiveHourDotHex = normalized
            defaults.set(normalized, forKey: Self.fiveHourDotHexKey)
        }
    }

    var weekDotHex: String {
        get { _weekDotHex }
        set {
            let normalized = Self.validHex(newValue) ?? Self.defaultWeekDotHex
            _weekDotHex = normalized
            defaults.set(normalized, forKey: Self.weekDotHexKey)
        }
    }

    // MARK: - Launch at login

    /// Reflects `SMAppService`. Setting applies asynchronously; on failure
    /// the flag reverts to the actual system state.
    var launchAtLoginEnabled: Bool {
        get { _launchAtLoginEnabled }
        set {
            _launchAtLoginEnabled = newValue
            Task { [launchAtLoginApply, launchAtLoginIsEnabled] in
                do {
                    try await launchAtLoginApply(newValue)
                    self._launchAtLoginEnabled = launchAtLoginIsEnabled()
                } catch {
                    self._launchAtLoginEnabled = launchAtLoginIsEnabled()
                }
            }
        }
    }

    // MARK: - Adaptive quota polling

    /// Whether adaptive quota polling (the UI term) applies; when false
    /// the configured interval is always used.
    var adaptivePollingEnabled: Bool {
        get { _adaptivePollingEnabled }
        set {
            _adaptivePollingEnabled = newValue
            defaults.set(newValue, forKey: Self.adaptivePollingEnabledKey)
        }
    }

    /// At/below this remaining percent the fast interval applies
    /// (clamped 1...100). Above it the configured interval is used.
    var fastPollLowThresholdPercent: Int {
        get { _fastPollLowThresholdPercent }
        set {
            let clamped = Self.clampPercent(newValue)
            _fastPollLowThresholdPercent = clamped
            defaults.set(clamped, forKey: Self.fastPollLowThresholdKey)
        }
    }

    /// The interval used at/below the fast threshold and near resets
    /// (clamped 10...3600).
    var fastPollIntervalSeconds: Int {
        get { _fastPollIntervalSeconds }
        set {
            let clamped = Self.clampInterval(newValue)
            _fastPollIntervalSeconds = clamped
            defaults.set(clamped, forKey: Self.fastPollIntervalKey)
        }
    }

    /// How often the ZCode task list is refreshed, in seconds (a small
    /// local sqlite read; clamped 1...600 on set).
    var taskPollIntervalSeconds: Int {
        get { _taskPollIntervalSeconds }
        set {
            let clamped = Self.clampTaskInterval(newValue)
            _taskPollIntervalSeconds = clamped
            defaults.set(clamped, forKey: Self.taskPollIntervalKey)
        }
    }

    /// Clamps a task poll interval to the supported 1...600 second range.
    static func clampTaskInterval(_ seconds: Int) -> Int {
        min(max(seconds, 1), 600)
    }

    /// Clamps a percent to 1...100.
    static func clampPercent(_ percent: Int) -> Int {
        min(max(percent, 1), 100)
    }

    // MARK: - Task list

    /// How many completed tasks the popover's task section keeps visible;
    /// 0 hides the completed group (clamped 0...10 on set). The default 3
    /// matches the popover's original hardcoded behavior.
    var completedTasksLimit: Int {
        get { _completedTasksLimit }
        set {
            let clamped = Self.clampCompletedLimit(newValue)
            _completedTasksLimit = clamped
            defaults.set(clamped, forKey: Self.completedTasksLimitKey)
        }
    }

    /// Clamps a completed-task limit to the supported 0...10 range.
    static func clampCompletedLimit(_ limit: Int) -> Int {
        min(max(limit, 0), 10)
    }

    // MARK: - Hex color helpers

    /// Parses "#RRGGBB" (or "RRGGBB", case-insensitive) into a color; nil
    /// when the string is not a valid hex color.
    static func color(fromHex hex: String) -> NSColor? {
        guard let normalized = validHex(hex) else {
            return nil
        }
        let value = UInt64(normalized.dropFirst(), radix: 16) ?? 0
        return NSColor(
            red: CGFloat((value >> 16) & 0xFF) / 255.0,
            green: CGFloat((value >> 8) & 0xFF) / 255.0,
            blue: CGFloat(value & 0xFF) / 255.0,
            alpha: 1
        )
    }

    /// Renders a color as "#RRGGBB" (uppercase).
    static func hex(fromColor color: NSColor) -> String {
        guard let rgb = color.usingColorSpace(.deviceRGB) else {
            return defaultFiveHourDotHex
        }
        func channel(_ component: CGFloat) -> Int {
            min(max(Int((component * 255).rounded()), 0), 255)
        }
        return String(format: "#%02X%02X%02X", channel(rgb.redComponent), channel(rgb.greenComponent), channel(rgb.blueComponent))
    }

    /// Normalizes a hex string to "#RRGGBB", or nil when invalid.
    static func validHex(_ hex: String) -> String? {
        var text = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("#") {
            text.removeFirst()
        }
        guard text.count == 6, UInt64(text, radix: 16) != nil else {
            return nil
        }
        return "#" + text.uppercased()
    }
}
