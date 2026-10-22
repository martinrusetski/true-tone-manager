import Foundation
import os.log

class TrueToneManager {
    static let shared = TrueToneManager()

    private let applicationMonitor: ApplicationMonitor
    private var trueToneController: TrueToneController?
    var preferenceStore: PreferenceStore
    private let log = OSLog(subsystem: "com.truetonemanager", category: "TrueToneManager")
    private var pendingRetry: DispatchWorkItem?
    private var retryGeneration: UInt64 = 0

    private static let defaultStateKey = "DefaultTrueToneState"

    private(set) var currentApplication: (bundleIdentifier: String, displayName: String)? {
        didSet {
            DispatchQueue.main.async { [weak self] in
                self?.onStateChanged?()
            }
        }
    }
    var currentTrueToneState: Bool = false {
        didSet {
            if hasLoadedInitialState && oldValue != currentTrueToneState {
                NotificationManager.shared.notifyTrueToneChanged(enabled: currentTrueToneState)
            }
            DispatchQueue.main.async { [weak self] in
                self?.onStateChanged?()
            }
        }
    }

    /// Guards state-change notifications so the first read at launch (which sets
    /// the state up from its `false` seed) doesn't fire a spurious notification.
    private var hasLoadedInitialState = false

    /// Baseline True Tone state applied to any app without an explicit rule.
    /// Captured from the live system state on first launch (we don't assume a
    /// hardcoded default), changeable from the menu, and persisted.
    var defaultTrueToneState: Bool = (UserDefaults.standard.object(forKey: TrueToneManager.defaultStateKey) as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(defaultTrueToneState, forKey: TrueToneManager.defaultStateKey)
        }
    }

    /// True Tone can be controlled right now (a capable display is active).
    var isTrueToneAvailable: Bool {
        return trueToneController?.isAvailable() ?? false
    }

    var onStateChanged: (() -> Void)?

    private init() {
        applicationMonitor = ApplicationMonitor()
        trueToneController = TrueToneController()
        preferenceStore = PreferenceStore()
    }

    init(controller: TrueToneController?, store: PreferenceStore, monitor: ApplicationMonitor) {
        self.trueToneController = controller
        self.preferenceStore = store
        self.applicationMonitor = monitor
    }

    func startAsync(completion: @escaping (Error?) -> Void) {
        do {
            try preferenceStore.loadPreferences()
        } catch {
            os_log(.error, log: log, "Failed to load preferences: %{public}@", error.localizedDescription)
        }

        // Read the real state *before* the monitor fires its initial app-change,
        // so the first rule is evaluated against the actual TrueTone state
        // rather than a stale default.
        if let controller = trueToneController {
            do {
                let state = try controller.getCurrentState()
                currentTrueToneState = state
                captureDefaultIfNeeded(state)
                os_log(.info, log: log, "TrueTone initial state: %{public}@", state ? "On" : "Off")
            } catch {
                os_log(.error, log: log, "Failed to get initial state: %{public}@", error.localizedDescription)
            }
        }
        hasLoadedInitialState = true

        applicationMonitor.delegate = self
        applicationMonitor.start()

        if trueToneController == nil {
            os_log(.error, log: log, "TrueTone controller not available")
            completion(TrueToneControllerError.unsupportedHardware)
        } else {
            completion(nil)
        }
    }

    /// Capture the live system state as the baseline the very first time we run,
    /// so we never assume a hardcoded default.
    private func captureDefaultIfNeeded(_ currentState: Bool) {
        if UserDefaults.standard.object(forKey: Self.defaultStateKey) == nil {
            defaultTrueToneState = currentState
            os_log(.info, log: log, "Captured baseline TrueTone default: %{public}@", currentState ? "On" : "Off")
        }
    }

    /// Re-evaluate after a display configuration change (lid open/close, display
    /// plugged/unplugged). Refreshes the known state and re-applies the current
    /// app's rule now that availability may have changed.
    func handleDisplayConfigurationChange() {
        cancelPendingRetry()
        refreshTrueToneState()
        if isTrueToneAvailable {
            applicationMonitor.refreshCurrentApplication()
        }
        DispatchQueue.main.async { [weak self] in
            self?.onStateChanged?()
        }
    }

    /// Set the baseline default and immediately re-apply the current app's rule
    /// (so changing the default takes effect for apps without an explicit rule).
    func setDefaultTrueTone(enabled: Bool) {
        defaultTrueToneState = enabled
        os_log(.info, log: log, "Default TrueTone set to %{public}@", enabled ? "On" : "Off")
        if let current = currentApplication {
            handleApplicationChange(bundleIdentifier: current.bundleIdentifier)
        }
    }

    func start() throws {
        try preferenceStore.loadPreferences()

        if let controller = trueToneController {
            let state = try controller.getCurrentState()
            currentTrueToneState = state
            os_log(.info, log: log, "TrueTone initial state: %{public}@", state ? "On" : "Off")
        } else {
            os_log(.error, log: log, "TrueTone controller not available - unsupported hardware")
        }
        hasLoadedInitialState = true

        applicationMonitor.delegate = self
        applicationMonitor.start()
    }

    func stop() {
        cancelPendingRetry()
        applicationMonitor.stop()

        do {
            try preferenceStore.savePreferences()
        } catch {
            os_log(.error, log: log, "Failed to save preferences on quit: %{public}@", error.localizedDescription)
        }
    }

    func handleApplicationChange(bundleIdentifier: String) {
        cancelPendingRetry()
        os_log(.info, log: log, "Application changed: %{public}@", bundleIdentifier)

        let targetState: Bool
        targetState = preferenceStore.getPreference(for: bundleIdentifier)?.trueToneEnabled
            ?? defaultTrueToneState

        guard isTrueToneAvailable else {
            os_log(.info, log: log, "TrueTone unavailable, skipping change for %{public}@", bundleIdentifier)
            return
        }

        os_log(.info, log: log, "Applying TrueTone %{public}@ for %{public}@",
               targetState ? "On" : "Off",
               bundleIdentifier)

        do {
            try applyTrueToneState(targetState)
            os_log(.info, log: log, "Successfully applied TrueTone %{public}@ for %{public}@",
                   targetState ? "On" : "Off",
                   bundleIdentifier)
        } catch {
            os_log(.error, log: log, "Failed to apply TrueTone state: %{public}@, retrying...",
                   error.localizedDescription)

            scheduleRetry(for: bundleIdentifier)
        }
    }

    private func cancelPendingRetry() {
        pendingRetry?.cancel()
        pendingRetry = nil
        retryGeneration &+= 1
    }

    private func scheduleRetry(for bundleIdentifier: String) {
        let generation = retryGeneration
        let retry = DispatchWorkItem { [weak self] in
            guard let self, generation == self.retryGeneration else { return }
            self.pendingRetry = nil

            // Check the live foreground app too: its activation may still be
            // waiting for the monitor's debounce timer.
            guard self.currentApplication?.bundleIdentifier == bundleIdentifier,
                  self.applicationMonitor.getCurrentApplication()?.bundleIdentifier == bundleIdentifier,
                  self.isTrueToneAvailable else {
                return
            }

            let targetState = self.preferenceStore.getPreference(for: bundleIdentifier)?.trueToneEnabled
                ?? self.defaultTrueToneState
            do {
                try self.applyTrueToneState(targetState)
                os_log(.info, log: self.log, "Retry succeeded for %{public}@", bundleIdentifier)
            } catch {
                os_log(.error, log: self.log, "Retry failed for %{public}@: %{public}@",
                       bundleIdentifier, error.localizedDescription)
            }
        }
        pendingRetry = retry
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: retry)
    }

    /// Refresh status without applying a rule, e.g. when opening the menu after
    /// the user changed True Tone in System Settings.
    func refreshTrueToneState() {
        guard let controller = trueToneController, controller.isAvailable(),
              let state = try? controller.getCurrentState() else { return }
        if currentTrueToneState != state {
            currentTrueToneState = state
        }
    }

    private func applyTrueToneState(_ enabled: Bool) throws {
        guard let controller = trueToneController else {
            throw TrueToneControllerError.unsupportedHardware
        }

        // The controller reads the actual system state and skips redundant
        // writes. The manager's cached state must never bypass that check.
        do {
            try controller.setTrueTone(enabled: enabled)
        } catch {
            refreshTrueToneState()
            throw error
        }
        if currentTrueToneState != enabled {
            currentTrueToneState = enabled
        }
    }

    func setPreferenceForCurrentApp(enabled: Bool) throws {
        guard let current = currentApplication else {
            throw ApplicationMonitorError.bundleIdentifierUnavailable
        }

        try setPreference(
            bundleIdentifier: current.bundleIdentifier,
            displayName: current.displayName,
            enabled: enabled
        )
    }

    func removePreferenceForCurrentApp() throws {
        guard let current = currentApplication else {
            throw ApplicationMonitorError.bundleIdentifierUnavailable
        }

        try removePreference(bundleIdentifier: current.bundleIdentifier)
    }

    /// Set (or replace) the rule for an arbitrary bundle identifier, e.g. from the
    /// Settings window's Apps pane. If it's the frontmost app, applies immediately.
    func setPreference(bundleIdentifier: String, displayName: String, enabled: Bool?) throws {
        let preference = AppPreference(
            bundleIdentifier: bundleIdentifier,
            trueToneEnabled: enabled,
            displayName: displayName
        )

        try preferenceStore.setPreference(preference)

        if bundleIdentifier == currentApplication?.bundleIdentifier {
            handleApplicationChange(bundleIdentifier: bundleIdentifier)
        }

        let ruleDescription = enabled.map { $0 ? "On" : "Off" } ?? "Use Default"
        os_log(.info, log: log, "Set preference for %{public}@: %{public}@",
               bundleIdentifier,
               ruleDescription)
    }

    /// Remove the rule for an arbitrary bundle identifier, e.g. from the Settings
    /// window's Apps pane. If it's the frontmost app, re-applies the default.
    func removePreference(bundleIdentifier: String) throws {
        try preferenceStore.removePreference(for: bundleIdentifier)

        if bundleIdentifier == currentApplication?.bundleIdentifier {
            handleApplicationChange(bundleIdentifier: bundleIdentifier)
        }

        os_log(.info, log: log, "Removed preference for %{public}@, restored default TrueTone %{public}@",
               bundleIdentifier, defaultTrueToneState ? "On" : "Off")
    }
}

extension TrueToneManager: ApplicationMonitorDelegate {
    func applicationDidChange(bundleIdentifier: String, displayName: String) {
        currentApplication = (bundleIdentifier, displayName)
        handleApplicationChange(bundleIdentifier: bundleIdentifier)
    }

    func applicationMonitoringFailed(error: ApplicationMonitorError) {
        os_log(.error, log: log, "Application monitoring failed: %{public}@", String(describing: error))
    }
}
