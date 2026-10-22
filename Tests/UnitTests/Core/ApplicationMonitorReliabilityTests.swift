import XCTest
@testable import TrueToneManager

final class ApplicationMonitorReliabilityTests: XCTestCase, ApplicationMonitorDelegate {
    private var client: ReliabilityWorkspaceClient!
    private var monitor: ApplicationMonitor!
    private var reportedApps: [String] = []

    override func setUp() {
        super.setUp()
        client = ReliabilityWorkspaceClient()
        monitor = ApplicationMonitor(systemClient: client)
        monitor.delegate = self
        monitor.start()
    }

    override func tearDown() {
        monitor.stop()
        monitor = nil
        client = nil
        reportedApps = []
        super.tearDown()
    }

    func testRapidReturnToOriginalAppCancelsPendingAppChange() {
        client.activate("com.test.b")
        client.activate("com.test.a")

        drainDebounce()

        XCTAssertEqual(reportedApps, ["com.test.a"])
    }

    func testDebounceReportsActualFrontmostAppInsteadOfStaleEvent() {
        client.activate("com.test.b")
        client.frontmostApp = ("com.test.c", "App C")

        drainDebounce()

        XCTAssertEqual(reportedApps, ["com.test.a", "com.test.c"])
    }

    func testUnidentifiedAppCancelsPendingIdentifiedApp() {
        client.activate("com.test.b")
        client.activate(nil)

        drainDebounce()

        XCTAssertEqual(reportedApps, ["com.test.a"])
    }

    func testStopCancelsPendingAppChange() {
        client.activate("com.test.b")
        monitor.stop()

        drainDebounce()

        XCTAssertEqual(reportedApps, ["com.test.a"])
    }

    func applicationDidChange(bundleIdentifier: String, displayName: String) {
        reportedApps.append(bundleIdentifier)
    }

    func applicationMonitoringFailed(error: ApplicationMonitorError) {}

    private func drainDebounce() {
        let drained = expectation(description: "Debounce deadline passed")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { drained.fulfill() }
        wait(for: [drained], timeout: 2)
    }
}
