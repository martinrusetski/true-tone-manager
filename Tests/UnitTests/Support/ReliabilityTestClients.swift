import Foundation
@testable import TrueToneManager

final class ReliabilityWorkspaceClient: ApplicationMonitorSystemClient {
    var frontmostApp: (bundleIdentifier: String?, displayName: String?)? = ("com.test.a", "App A")
    private let center = NotificationCenter()
    private let activation = Notification.Name("ReliabilityTestActivation")

    func frontmostApplication() -> (bundleIdentifier: String?, displayName: String?)? {
        frontmostApp
    }

    func subscribeToAppChanges(observer: Any, selector: Selector) {
        center.addObserver(observer, selector: selector, name: activation, object: nil)
    }

    func unsubscribeFromAppChanges(observer: Any) {
        center.removeObserver(observer)
    }

    func extractAppInfo(from notification: Notification) -> (bundleIdentifier: String?, displayName: String?)? {
        frontmostApp
    }

    func activate(_ bundleIdentifier: String?) {
        frontmostApp = (bundleIdentifier, bundleIdentifier)
        center.post(name: activation, object: nil)
    }
}

final class ReliabilityTrueToneClient: TrueToneSystemClient {
    var state = false
    var available = true
    var ignoredWrites = 0
    private(set) var writes: [Bool] = []

    func isSupported() -> Bool { true }
    func isAvailable() -> Bool { available }
    func getEnabled() -> Bool { state }

    func setEnabled(_ enabled: Bool) {
        writes.append(enabled)
        if ignoredWrites > 0 {
            ignoredWrites -= 1
        } else {
            state = enabled
        }
    }
}
