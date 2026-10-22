import XCTest
@testable import TrueToneManager

final class TrueToneManagerReliabilityTests: XCTestCase {
    private var client: ReliabilityTrueToneClient!
    private var workspace: ReliabilityWorkspaceClient!
    private var store: PreferenceStore!
    private var manager: TrueToneManager!
    private var directory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TrueToneReliabilityTests-\(UUID().uuidString)")
        client = ReliabilityTrueToneClient()
        workspace = ReliabilityWorkspaceClient()
        store = PreferenceStore(preferencesURL: directory.appendingPathComponent("preferences.json"))
        manager = TrueToneManager(
            controller: TrueToneController(systemClient: client),
            store: store,
            monitor: ApplicationMonitor(systemClient: workspace)
        )
        try store.setPreference(AppPreference(bundleIdentifier: "com.test.a", trueToneEnabled: true, displayName: "App A"))
        try store.setPreference(AppPreference(bundleIdentifier: "com.test.b", trueToneEnabled: false, displayName: "App B"))
    }

    override func tearDownWithError() throws {
        manager.stop()
        manager = nil
        store = nil
        client = nil
        workspace = nil
        try FileManager.default.removeItem(at: directory)
        directory = nil
        try super.tearDownWithError()
    }

    func testRetryDoesNotOverrideNewlyActiveAppsRule() {
        failFirstActivation()
        activate("com.test.b")

        drainRetry()

        XCTAssertFalse(client.state)
        XCTAssertEqual(client.writes, [true])
        XCTAssertEqual(manager.currentApplication?.bundleIdentifier, "com.test.b")
    }

    func testRetryDoesNotApplyWhenFrontmostAppChangesBeforeMonitorReportsIt() {
        failFirstActivation()
        workspace.frontmostApp = ("com.test.b", "App B")

        drainRetry()

        XCTAssertFalse(client.state)
        XCTAssertEqual(client.writes, [true])
    }

    func testEditingCurrentRuleInvalidatesOldRetry() throws {
        failFirstActivation()
        try manager.setPreference(bundleIdentifier: "com.test.a", displayName: "App A", enabled: false)

        drainRetry()

        XCTAssertFalse(client.state)
        XCTAssertEqual(client.writes, [true])
    }

    func testRetryReadsLatestStoredRule() throws {
        failFirstActivation()
        try store.setPreference(AppPreference(bundleIdentifier: "com.test.a", trueToneEnabled: false, displayName: "App A"))

        drainRetry()

        XCTAssertFalse(client.state)
        XCTAssertEqual(client.writes, [true])
    }

    func testStopInvalidatesPendingRetry() {
        failFirstActivation()
        manager.stop()

        drainRetry()

        XCTAssertFalse(client.state)
        XCTAssertEqual(client.writes, [true])
    }

    func testDisplayChangeInvalidatesPendingRetry() {
        failFirstActivation()
        client.available = false
        manager.handleDisplayConfigurationChange()
        client.available = true

        drainRetry()

        XCTAssertFalse(client.state)
        XCTAssertEqual(client.writes, [true])
    }

    func testTransientFailureStillRetriesCurrentRule() {
        failFirstActivation()

        drainRetry()

        XCTAssertTrue(client.state)
        XCTAssertTrue(manager.currentTrueToneState)
        XCTAssertEqual(client.writes, [true, true])
    }

    func testExternalSystemChangeDoesNotBypassOffRule() {
        manager.currentTrueToneState = false
        client.state = true

        activate("com.test.b")

        XCTAssertFalse(client.state)
        XCTAssertFalse(manager.currentTrueToneState)
        XCTAssertEqual(client.writes, [false])
    }

    func testStaleCacheRefreshesWithoutWritingWhenSystemAlreadyMatchesRule() {
        manager.currentTrueToneState = true
        client.state = false

        activate("com.test.b")

        XCTAssertFalse(manager.currentTrueToneState)
        XCTAssertTrue(client.writes.isEmpty)
    }

    func testStatusRefreshReadsSystemWithoutApplyingRule() {
        client.state = true

        manager.refreshTrueToneState()

        XCTAssertTrue(manager.currentTrueToneState)
        XCTAssertTrue(client.writes.isEmpty)
    }

    func testStatusRefreshLeavesUnavailableDisplayUnchanged() {
        client.state = true
        client.available = false

        manager.refreshTrueToneState()

        XCTAssertFalse(manager.currentTrueToneState)
        XCTAssertTrue(client.writes.isEmpty)
    }

    func testDisplayChangeAppliesLiveFrontmostAppsRule() throws {
        try manager.start()
        workspace.frontmostApp = ("com.test.b", "App B")

        manager.handleDisplayConfigurationChange()

        XCTAssertEqual(manager.currentApplication?.bundleIdentifier, "com.test.b")
        XCTAssertFalse(client.state)
        XCTAssertFalse(manager.currentTrueToneState)
        XCTAssertEqual(client.writes, [true, false])
    }

    func testDisplayRefreshKeepsMonitorInSyncWhenReturningToPreviousApp() throws {
        try manager.start()
        workspace.activate("com.test.b")
        manager.handleDisplayConfigurationChange()
        workspace.activate("com.test.a")

        drainRetry()

        XCTAssertEqual(manager.currentApplication?.bundleIdentifier, "com.test.a")
        XCTAssertTrue(client.state)
        XCTAssertTrue(manager.currentTrueToneState)
    }

    private func activate(_ bundleIdentifier: String) {
        workspace.frontmostApp = (bundleIdentifier, bundleIdentifier)
        manager.applicationDidChange(bundleIdentifier: bundleIdentifier, displayName: bundleIdentifier)
    }

    private func failFirstActivation() {
        client.ignoredWrites = 1
        activate("com.test.a")
        XCTAssertFalse(client.state)
        XCTAssertEqual(client.writes, [true])
    }

    private func drainRetry() {
        let drained = expectation(description: "Retry deadline passed")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) { drained.fulfill() }
        wait(for: [drained], timeout: 3)
    }
}
