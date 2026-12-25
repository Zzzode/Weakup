import Foundation

@MainActor
public enum UserDefaultsStore {
    public static let shared: UserDefaults = {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            let suiteName = "WeakupTests.\(ProcessInfo.processInfo.processIdentifier)"
            return UserDefaults(suiteName: suiteName) ?? .standard
        }
        return .standard
    }()
}

// UserDefaults Keys

/// Centralized UserDefaults key management for the Weakup application.
/// All keys follow the "Weakup" prefix convention for namespace isolation.
public enum UserDefaultsKeys {

    // CaffeineViewModel Keys

    /// Whether sound feedback is enabled when toggling sleep prevention.
    public static let soundEnabled = "WeakupSoundEnabled"

    /// Whether timer mode is currently enabled.
    public static let timerMode = "WeakupTimerMode"

    /// The duration in seconds for timer mode.
    public static let timerDuration = "WeakupTimerDuration"

    /// Whether to show countdown in the menu bar.
    public static let showCountdownInMenuBar = "WeakupShowCountdownInMenuBar"

    /// Whether the first-use explanation for Turn Off Display has been accepted.
    public static let hasExplainedDisplayOff = "WeakupHasExplainedDisplayOff"

    // Closed-Lid Sleep Keys

    /// Whether "keep awake with the lid closed" is enabled.
    public static let closedLidSleepEnabled = "WeakupClosedLidSleepEnabled"

    /// Crash marker: whether Weakup raised the system-wide SleepDisabled flag.
    public static let closedLidSleepOwnsFlag = "WeakupClosedLidSleepOwnsFlag"

    /// Whether Weakup's authorization installer last succeeded. Kept separately
    /// from sudo preflight so authorization can still be removed when listing
    /// requires a password or cannot access `/etc/sudoers.d`.
    public static let closedLidAuthorizationInstalled = "WeakupClosedLidAuthorizationInstalled"

    // Notification Keys

    /// Whether notifications are enabled for timer expiry.
    public static let notificationsEnabled = "WeakupNotificationsEnabled"

    // Appearance Keys

    /// The current app language (stored as AppLanguage.rawValue).
    public static let language = "WeakupLanguage"

    /// The current theme (stored as AppTheme.rawValue).
    public static let theme = "WeakupTheme"

    /// The current icon style (stored as IconStyle.rawValue).
    public static let iconStyle = "WeakupIconStyle"

    // Hotkey Keys

    /// The hotkey configuration (stored as JSON-encoded HotkeyConfig).
    public static let hotkeyConfig = "WeakupHotkeyConfig"

    /// Whether to override detected hotkey conflicts.
    public static let hotkeyOverrideConflicts = "WeakupOverrideConflicts"

    // History Keys

    /// The activity history (stored as JSON-encoded [ActivitySession]).
    public static let activityHistory = "WeakupActivityHistory"

    // Utility

    /// All UserDefaults keys used by the application.
    /// Useful for cleanup during testing or app reset.
    public static let all: [String] = [
        soundEnabled,
        timerMode,
        timerDuration,
        showCountdownInMenuBar,
        hasExplainedDisplayOff,
        closedLidSleepEnabled,
        closedLidSleepOwnsFlag,
        closedLidAuthorizationInstalled,
        notificationsEnabled,
        language,
        theme,
        iconStyle,
        hotkeyConfig,
        hotkeyOverrideConflicts,
        activityHistory
    ]

    /// Removes all Weakup-related keys from the given UserDefaults instance.
    /// - Parameter defaults: The UserDefaults instance to clean.
    @MainActor
    public static func removeAll(from defaults: UserDefaults = UserDefaultsStore.shared) {
        for key in all {
            defaults.removeObject(forKey: key)
        }
    }
}
