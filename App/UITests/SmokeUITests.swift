import CryptoKit
import Darwin
import XCTest

/// GUI smoke tests. The app runs with `-ui-testing` (no real device discovery) and
/// `-demo-mode` (a clearly labelled simulated iPhone), so results are deterministic.
@MainActor
final class SmokeUITests: XCTestCase {
    var app: XCUIApplication!

    override func setUp() async throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-ui-testing", "YES", "-demo-mode", "YES", "-ApplePersistenceIgnoreState", "YES"]
        app.launchEnvironment["IDT_RESTORE_HELPERS"] = ""
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5), "The test app must be in the foreground before native UI interaction")
    }

    override func tearDown() async throws {
        app.terminate()
    }

    private func attachScreenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func openWorkspace(_ identifier: String) {
        let item = app.descendants(matching: .any)["sidebar-\(identifier)"]
        guard item.waitForExistence(timeout: 5) else {
            XCTFail("Missing sidebar item \(identifier)")
            return
        }
        if identifier != "activity" {
            let sidebar = app.descendants(matching: .any)["workspace-sidebar"]
            guard sidebar.waitForExistence(timeout: 5) else {
                XCTFail("Missing workspace sidebar")
                return
            }
            // Native outline containers can report unhittable while their controls are
            // reachable. Check a visible sidebar button before scrolling, then the target row.
            guard app.buttons["action-palette"].isHittable else {
                attachScreenshot("unreachable-sidebar-\(identifier)")
                XCTFail("The sidebar Action Palette button is not reachable. Make the test app window visible before running native UI tests.")
                return
            }
            for _ in 0..<8 {
                let viewport = sidebar.frame
                let itemFrame = item.frame
                guard viewport.width > 0, viewport.height > 0 else {
                    XCTFail("Workspace sidebar has no visible viewport: \(viewport)")
                    return
                }
                let hasItemFrame: Bool = itemFrame.width > 0 && itemFrame.height > 0
                if hasItemFrame && viewport.contains(itemFrame) { break }
                // Native Lists give unloaded offscreen rows a zero-sized frame. Scrolling
                // toward their reported vertical position loads their actual row geometry.
                if hasItemFrame && (itemFrame.minX < viewport.minX || itemFrame.maxX > viewport.maxX) {
                    XCTFail("Sidebar item \(identifier) does not fit its viewport: \(itemFrame) in \(viewport)")
                    return
                }
                let deltaY: CGFloat = itemFrame.maxY > viewport.maxY
                    ? -(itemFrame.maxY - viewport.maxY + itemFrame.height)
                    : viewport.minY - itemFrame.minY + itemFrame.height
                sidebar.scroll(byDeltaX: 0, deltaY: deltaY)
            }
            guard item.frame.width > 0, item.frame.height > 0,
                  sidebar.frame.contains(item.frame) else {
                XCTFail("Sidebar item \(identifier) remains outside its viewport after eight scrolls: \(item.frame) in \(sidebar.frame)")
                return
            }
        }
        guard item.isHittable else {
            attachScreenshot("unreachable-sidebar-\(identifier)")
            XCTFail("Sidebar item \(identifier) is not reachable")
            return
        }
        item.click()
        XCTAssertTrue(app.descendants(matching: .any)["workspace-\(identifier)"].waitForExistence(timeout: 5), "Missing content for \(identifier)")
        XCTAssertFalse(app.buttons["running-operations"].exists, "Opening \(identifier) must not start an operation")
    }

    private func openSection(_ sectionIdentifier: String, contentIdentifier: String) {
        let section = app.descendants(matching: .any)[sectionIdentifier]
        XCTAssertTrue(section.waitForExistence(timeout: 5), "Missing section \(sectionIdentifier)")
        section.click()
        XCTAssertTrue(app.descendants(matching: .any)[contentIdentifier].waitForExistence(timeout: 5), "Missing content for \(sectionIdentifier)")
        XCTAssertFalse(app.buttons["running-operations"].exists, "Opening \(sectionIdentifier) must not start an operation")
    }

    func testWindowOpensAtUsableSizeOnALaptopDisplay() throws {
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        let frame = window.frame
        XCTAssertGreaterThanOrEqual(frame.width, 900, "Window too narrow: \(frame)")
        XCTAssertGreaterThanOrEqual(frame.height, 560, "Window too short: \(frame)")
        // A 13-inch MacBook Air is 1280×800 points (minus menu bar and Dock).
        XCTAssertLessThanOrEqual(frame.width, 1280, "Window wider than a laptop display: \(frame)")
        XCTAssertLessThanOrEqual(frame.height, 760, "Window taller than a laptop display: \(frame)")
        attachScreenshot("overview")
    }

    func testDemoModeIsClearlyLabelled() throws {
        XCTAssertTrue(app.descendants(matching: .any)["demo-banner"].waitForExistence(timeout: 10))
    }

    func testFirmwareToolsAreBundled() throws {
        // The native UI test runner and app are sibling products in this build directory.
        let appBundle = Bundle.main.bundleURL.deletingLastPathComponent()
            .appendingPathComponent("iOS Developer Toolkit (Swift).app", isDirectory: true)
        let helpers = appBundle.appendingPathComponent("Contents/Helpers", isDirectory: true)
        for name in ["idevicerestore", "irecovery"] {
            let helper = helpers.appendingPathComponent(name)
            XCTAssertTrue(FileManager.default.isExecutableFile(atPath: helper.path), "Missing executable firmware helper: \(helper.path)")
        }
        let licenses = appBundle.appendingPathComponent("Contents/Resources/Licenses/restore-helpers", isDirectory: true)
        for relativePath in ["SOURCES.txt", "idevicerestore/COPYING", "libirecovery/COPYING"] {
            XCTAssertTrue(FileManager.default.isReadableFile(atPath: licenses.appendingPathComponent(relativePath).path), "Missing firmware license or source manifest: \(relativePath)")
        }
        openWorkspace("firmware")
        XCTAssertFalse(app.descendants(matching: .any)["firmware.helper-problem"].exists, "The Firmware page must locate its bundled tools without an environment override")
    }

    func testEveryWorkspaceOpens() throws {
        let workspaces = ["overview", "device", "readiness", "location", "liveLogs", "actions", "apps", "backup", "installApp", "evidence", "externalTools", "help", "safety", "firmware", "securityAnalysis"]
        for workspace in workspaces {
            openWorkspace(workspace)
            attachScreenshot(workspace)
        }
        XCTAssertFalse(app.descendants(matching: .any)["sidebar-developerImage"].exists, "Developer Image belongs inside Device & DDI")
        openWorkspace("activity")
        XCTAssertTrue(app.descendants(matching: .any)["session-activity-empty"].waitForExistence(timeout: 5), "Navigation must not execute a journalled operation")
    }

    func testGroupedWorkspacesExposeTheirExistingSections() throws {
        openWorkspace("device")
        XCTAssertTrue(app.descendants(matching: .any)["device-sections"].waitForExistence(timeout: 5))
        openSection("device-section-developerImage", contentIdentifier: "workspace-developerImage")
        XCTAssertFalse(app.buttons["mount-ddi"].isEnabled, "Mounting must remain disabled in Demo Mode")
        openSection("device-section-device", contentIdentifier: "workspace-device")

        openWorkspace("readiness")
        XCTAssertTrue(app.descendants(matching: .any)["capability-sections"].waitForExistence(timeout: 5))
        openSection("capability-section-compatibility", contentIdentifier: "capability-content-compatibility")
        openSection("capability-section-current", contentIdentifier: "capability-content-current")

        openWorkspace("backup")
        XCTAssertTrue(app.descendants(matching: .any)["backup-sections"].waitForExistence(timeout: 5))
        for section in ["ufade", "mvt", "mobileBackup2"] {
            openSection("backup-section-\(section)", contentIdentifier: "backup-content-\(section)")
        }
        openWorkspace("activity")
        XCTAssertTrue(app.descendants(matching: .any)["session-activity-empty"].waitForExistence(timeout: 5))
    }

    func testLegacyDeveloperImageShortcutOpensItsGroupedRoute() throws {
        app.typeKey("3", modifierFlags: .command)
        XCTAssertTrue(app.descendants(matching: .any)["workspace-developerImage"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["sidebar-device"].isSelected, "Device & DDI stays selected for the legacy Developer Image route")
        XCTAssertTrue(app.descendants(matching: .any)["device-section-developerImage"].exists)
        app.typeKey("2", modifierFlags: .command)
        XCTAssertTrue(app.descendants(matching: .any)["workspace-device"].waitForExistence(timeout: 5))
        app.typeKey(.rightArrow, modifierFlags: [.command, .option])
        XCTAssertTrue(app.descendants(matching: .any)["workspace-readiness"].waitForExistence(timeout: 5))
        app.typeKey(.leftArrow, modifierFlags: [.command, .option])
        XCTAssertTrue(app.descendants(matching: .any)["workspace-device"].waitForExistence(timeout: 5))
    }

    func testNavigationUtilitiesAreReachable() throws {
        for identifier in ["action-palette", "sidebar-activity", "export-workspace", "import-workspace", "target-picker", "retry-scan", "workspace-controls"] {
            let control = app.descendants(matching: .any)[identifier]
            XCTAssertTrue(control.waitForExistence(timeout: 5), "Missing navigation control \(identifier)")
            XCTAssertTrue(control.isHittable, "Navigation control \(identifier) is not reachable")
        }
        app.descendants(matching: .any)["workspace-controls"].click()
        for identifier in ["reconnect-guide", "demo-mode-toggle", "keyboard-help", "create-support-bundle"] {
            XCTAssertTrue(app.descendants(matching: .any)[identifier].waitForExistence(timeout: 5), "Missing workspace menu control \(identifier)")
        }
        app.typeKey(.escape, modifierFlags: [])
        app.buttons["action-palette"].click()
        XCTAssertTrue(app.textFields["palette-search"].waitForExistence(timeout: 5))
        app.typeKey(.escape, modifierFlags: [])
        openWorkspace("activity")
        XCTAssertTrue(app.descendants(matching: .any)["session-activity-empty"].waitForExistence(timeout: 5))
    }

    func testSecurityAnalysisRequiresEvidenceAndExposesEverySection() throws {
        app.descendants(matching: .any)["sidebar-securityAnalysis"].click()
        let sections = app.descendants(matching: .any)["security-sections"]
        XCTAssertTrue(sections.waitForExistence(timeout: 5))
        app.descendants(matching: .any)["security-section-analyze"].click()
        let run = app.buttons["security-run"]
        XCTAssertTrue(run.waitForExistence(timeout: 5))
        XCTAssertFalse(run.isEnabled, "Security Analysis must require explicit evidence selection")
        app.descendants(matching: .any)["security-section-intelligence"].click()
        XCTAssertTrue(app.buttons["security-update-intelligence"].waitForExistence(timeout: 5))
        app.descendants(matching: .any)["security-section-reports"].click()
        XCTAssertTrue(app.staticTexts["security-reports-empty"].waitForExistence(timeout: 5))
        attachScreenshot("security-analysis")
    }

    func testDemoActionsAreBlockedWithExplanation() throws {
        app.descendants(matching: .any)["sidebar-actions"].click()
        let action = app.descendants(matching: .any)["action-battery"]
        XCTAssertTrue(action.waitForExistence(timeout: 5))
        action.click()
        let run = app.buttons["run-action"]
        XCTAssertTrue(run.waitForExistence(timeout: 5))
        XCTAssertFalse(run.isEnabled, "Actions must be disabled in Demo Mode")
        attachScreenshot("action-detail")
    }

    func testCommandCategoriesExposeExistingActionsWithoutExecuting() throws {
        openWorkspace("actions")
        let categories: [(key: String, action: String)] = [
            ("device-basics", "battery"),
            ("apps-files", "app-query"),
            ("logging-capture", "packet-capture"),
            ("developer-dvt", "screenshot"),
            ("web-discovery", "web-tabs"),
            ("device-actions", "launch-app"),
            ("simulator", "sim-boot"),
        ]
        for category in categories {
            let picker = app.descendants(matching: .any)["command-categories"]
            guard picker.waitForExistence(timeout: 5) else {
                XCTFail("Missing Command Center category picker")
                return
            }
            picker.click()
            let option = app.descendants(matching: .any)["command-category-\(category.key)"]
            guard option.waitForExistence(timeout: 5) else {
                XCTFail("Missing command category \(category.key)")
                return
            }
            option.click()
            let action = app.descendants(matching: .any)["action-\(category.action)"]
            guard action.waitForExistence(timeout: 5) else {
                XCTFail("Command category \(category.key) does not expose \(category.action)")
                return
            }
            let unrelatedAction: String = category.key == "device-basics" ? "sim-boot" : "battery"
            XCTAssertFalse(app.descendants(matching: .any)["action-\(unrelatedAction)"].exists, "Command category \(category.key) must filter unrelated actions")
            XCTAssertFalse(app.buttons["running-operations"].exists, "Choosing \(category.key) must not execute an action")
        }
    }

    func testPaletteReopensTheSameActionAfterChangingItsCategory() throws {
        openWorkspace("actions")
        let battery = app.descendants(matching: .any)["action-battery"]
        guard battery.waitForExistence(timeout: 5) else {
            XCTFail("Missing battery action in Command Center")
            return
        }
        battery.click()
        let picker = app.descendants(matching: .any)["command-categories"]
        guard picker.waitForExistence(timeout: 5) else {
            XCTFail("Missing Command Center category picker")
            return
        }
        picker.click()
        let captureCategory = app.descendants(matching: .any)["command-category-logging-capture"]
        guard captureCategory.waitForExistence(timeout: 5) else {
            XCTFail("Missing logging and capture category")
            return
        }
        captureCategory.click()
        XCTAssertFalse(battery.exists, "The logging filter must hide the battery action")
        XCTAssertTrue(app.buttons["run-action"].exists, "Filtering must retain the selected battery action's detail")

        app.typeKey("k", modifierFlags: .command)
        let search = app.textFields["palette-search"]
        guard search.waitForExistence(timeout: 5) else {
            XCTFail("Action Palette search did not open")
            return
        }
        search.typeText("Battery snapshot\r")
        XCTAssertTrue(battery.waitForExistence(timeout: 5), "Palette navigation must reveal an action even when its ID is already selected")
        let run = app.buttons["run-action"]
        XCTAssertTrue(run.waitForExistence(timeout: 5))
        XCTAssertFalse(run.isEnabled, "Palette navigation must preserve the Demo Mode execution block")
        XCTAssertFalse(app.buttons["running-operations"].exists, "Palette navigation must not execute the action")
    }

    func testDeveloperImageCardShowsStateAndBlocksDemoMount() throws {
        // The Device page summarizes the state and opens the Developer Image page.
        app.descendants(matching: .any)["sidebar-device"].click()
        let open = app.buttons["open-developer-image"]
        XCTAssertTrue(open.waitForExistence(timeout: 10), "The Device page does not link to the Developer Image page")
        open.click()
        XCTAssertTrue(app.descendants(matching: .any)["ddi-state"].waitForExistence(timeout: 10), "The developer image state is not shown")
        XCTAssertTrue(app.descendants(matching: .any)["ddi-mechanism"].exists, "The mount method choice is missing")
        let mount = app.buttons["mount-ddi"]
        XCTAssertTrue(mount.waitForExistence(timeout: 5))
        XCTAssertFalse(mount.isEnabled, "Mounting must be disabled in Demo Mode")
        attachScreenshot("developer-image")
    }

    func testFirmwareRequiresValidationAndBlocksDemoInstall() throws {
        openWorkspace("firmware")
        let install = app.buttons["firmware.install"]
        XCTAssertTrue(install.waitForExistence(timeout: 5))
        XCTAssertFalse(install.isEnabled, "A demo device cannot supply a validated install plan")
        XCTAssertTrue(app.descendants(matching: .any)["firmware.readiness"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["firmware.file"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["firmware.mode"].exists)
        let watchRecovery = app.descendants(matching: .any)["firmware.watch-recovery"]
        XCTAssertTrue(watchRecovery.waitForExistence(timeout: 5))
        XCTAssertFalse(watchRecovery.isEnabled, "Recovery probes must be disabled in Demo Mode")
        attachScreenshot("firmware-readiness")
    }

    func testCommandPaletteNavigates() throws {
        app.typeKey("k", modifierFlags: .command)
        let search = app.textFields["palette-search"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.typeText("Location Lab\r")
        XCTAssertTrue(app.textFields["latitude-field"].waitForExistence(timeout: 5))
        attachScreenshot("location-lab")
    }

    func testLocationLabValidatesInput() throws {
        app.descendants(matching: .any)["sidebar-location"].click()
        let latitude = app.textFields["latitude-field"]
        XCTAssertTrue(latitude.waitForExistence(timeout: 5))
        latitude.doubleClick()
        latitude.typeKey("a", modifierFlags: .command)
        latitude.typeText("123")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "value CONTAINS 'latitude from -90 to 90'")).firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["set-location"].isEnabled)
    }

    func testMinimumSizeKeepsControlsReachable() throws {
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        // Drag the bottom-right corner inward as far as it goes.
        let corner = window.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 1)).withOffset(CGVector(dx: -2, dy: -2))
        corner.press(forDuration: 0.2, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.1)))
        XCTAssertGreaterThanOrEqual(window.frame.width, 899)
        XCTAssertGreaterThanOrEqual(window.frame.height, 559)
        app.descendants(matching: .any)["sidebar-location"].click()
        XCTAssertTrue(app.buttons["set-location"].waitForExistence(timeout: 5))
        attachScreenshot("minimum-size-location")
    }
}

/// Hosted acceptance for the real finalizer, App operation journal, and native errors.
@MainActor
final class EvidenceFinalizationUITests: XCTestCase {
    private enum Scenario: String, Codable {
        case complete, partial, failed, stoppedEarly, metadataUnwritable

        var journalOutcome: JournalOutcome {
            switch self {
            case .complete: return .succeeded
            case .stoppedEarly: return .cancelled
            case .partial, .failed, .metadataUnwritable: return .failed
            }
        }

        var manifestOutcome: ManifestOutcome? {
            switch self {
            case .complete: return .complete
            case .partial, .stoppedEarly: return .partial
            case .failed: return .failed
            case .metadataUnwritable: return nil
            }
        }
    }

    private enum JournalOutcome: String, Codable {
        case succeeded, failed, cancelled

        var label: String {
            switch self {
            case .succeeded: return "Succeeded"
            case .failed: return "Failed"
            case .cancelled: return "Cancelled"
            }
        }
    }

    private enum ManifestOutcome: String, Codable {
        case complete, partial, failed
    }

    private struct AppReceipt: Decodable {
        let owner: String
        let scenario: Scenario
        let caseRelativePath: String
        let recordID: String
        let recordOutcome: JournalOutcome
        let returnedManifestOutcome: ManifestOutcome?
        let returnedManifestStoppedEarly: Bool?
        let presentedErrorMessage: String?
        let statusMessage: String?
    }

    private struct CaseManifest: Decodable {
        let outcome: ManifestOutcome
        let stoppedEarly: Bool

        enum CodingKeys: String, CodingKey {
            case outcome
            case stoppedEarly = "stopped_early"
        }
    }

    private struct OwnedDirectory {
        let url: URL
        let device: dev_t
        let inode: ino_t
        let owner: String
    }

    private struct FileReceipt: Encodable {
        let path: String
        let bytes: Int
        let sha256: String
    }

    private struct TestReceipt: Encodable {
        let owner: String
        let scenario: Scenario
        let recordID: String
        let recordOutcome: JournalOutcome
        let renderedOutcome: String
        let manifestOutcome: ManifestOutcome?
        let stoppedEarly: Bool?
        let copiedFiles: [FileReceipt]
        let ownedRootRemoved: Bool
    }

    private struct AcceptanceFailure: Error, LocalizedError, CustomStringConvertible {
        let description: String
        var errorDescription: String? { description }
    }

    private var application: XCUIApplication?
    private var ownedDirectory: OwnedDirectory?
    private let rawBytes = Data("owned native acceptance bytes; no acquisition\n".utf8)

    override func setUp() async throws {
        continueAfterFailure = false
        guard ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true",
              ProcessInfo.processInfo.environment["IDT_EVIDENCE_NATIVE_ACCEPTANCE"] == "1" else {
            throw XCTSkip("Evidence finalization native acceptance runs only in its hosted opt-in step.")
        }
    }

    override func tearDown() async throws {
        if let application, application.state != .notRunning { application.terminate() }
        application = nil
        if let ownedDirectory { try removeOwnedDirectory(ownedDirectory) }
        ownedDirectory = nil
    }

    func testCompleteFinalizationRecordsSucceeded() throws { try exercise(.complete) }
    func testPartialFinalizationRecordsFailed() throws { try exercise(.partial) }
    func testFailedIdentificationRecordsFailed() throws { try exercise(.failed) }
    func testStoppedFinalizationRecordsCancelled() throws { try exercise(.stoppedEarly) }
    func testMetadataWriteFailureShowsErrorAndRecordsFailed() throws { try exercise(.metadataUnwritable) }

    private func exercise(_ scenario: Scenario) throws {
        let owner = UUID().uuidString.lowercased()
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("idt-evidence-native-\(owner)", isDirectory: true)
        try makePrivateDirectory(root)
        let identity = try metadata(root)
        let owned = OwnedDirectory(url: root, device: identity.st_dev, inode: identity.st_ino, owner: owner)
        ownedDirectory = owned

        let app = XCUIApplication()
        application = app
        app.launchArguments = ["-ui-testing", "YES", "-demo-mode", "YES", "-evidence-native-acceptance", "YES", "-workspace", "activity", "-ApplePersistenceIgnoreState", "YES"]
        app.launchEnvironment["IDT_RESTORE_HELPERS"] = ""
        app.launchEnvironment["GITHUB_ACTIONS"] = "true"
        app.launchEnvironment["IDT_EVIDENCE_NATIVE_ACCEPTANCE"] = "1"
        app.launchEnvironment["IDT_EVIDENCE_OWNER"] = owner
        app.launchEnvironment["IDT_EVIDENCE_ROOT"] = root.path
        app.launchEnvironment["IDT_EVIDENCE_SCENARIO"] = scenario.rawValue
        app.launch()
        app.activate()
        try require(app.wait(for: .runningForeground, timeout: 10), "The acceptance App did not reach the foreground.")
        let phase = app.descendants(matching: .any)["evidence-acceptance-phase"]
        try waitForTextValue(phase, "ready")
        let run = app.buttons["evidence-acceptance-run"]
        try require(run.waitForExistence(timeout: 5) && run.isHittable && run.isEnabled, "The guarded finalization action is unavailable.")
        run.click()

        if scenario == .partial || scenario == .failed || scenario == .metadataUnwritable {
            try inspectAndDismissError(app, scenario: scenario, root: root)
        }
        if scenario == .stoppedEarly {
            let toast = app.descendants(matching: .any)["status-toast-message"]
            try require(toast.waitForExistence(timeout: 5), "The actual stopped-early status is missing.")
            try require(try textValue(toast).contains("stopped early"), "The actual stopped-early status is missing.")
            try require(toast.frame.width > 0 && toast.frame.height > 0 && app.windows.firstMatch.frame.contains(toast.frame), "The actual stopped-early status is outside its visible window.")
        }
        try waitForTextValue(phase, "recorded")
        let appReceiptData = try boundedData(root.appendingPathComponent("app-receipt.json"), limit: 65_536)
        let receipt = try JSONDecoder().decode(AppReceipt.self, from: appReceiptData)
        try require(receipt.owner == owner && receipt.scenario == scenario, "The App receipt belongs to another acceptance case.")
        try require(receipt.recordOutcome == scenario.journalOutcome, "The actual journal outcome does not match the finalized result.")
        try require(receipt.returnedManifestOutcome == scenario.manifestOutcome, "AppModel.run returned the wrong finalization result.")
        try require(!receipt.recordID.isEmpty && receipt.recordID.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }, "The receipt has an invalid journal record identifier.")
        let outcome = app.descendants(matching: .any)["session-activity-outcome-\(receipt.recordID)"]
        try waitForTextValue(outcome, scenario.journalOutcome.label)
        try require(outcome.frame.width > 0 && outcome.frame.height > 0 && app.windows.firstMatch.frame.contains(outcome.frame) && outcome.isHittable, "The actual journal outcome is not rendered and reachable in its window.")
        let renderedOutcome = try textValue(outcome)
        if scenario == .complete || scenario == .stoppedEarly {
            try require(!app.descendants(matching: .any)["error-sheet"].exists, "An unexpected native error is presented.")
            try require(receipt.presentedErrorMessage == nil, "The App recorded an unexpected presented error.")
        } else {
            try require(receipt.presentedErrorMessage?.isEmpty == false, "The real operation did not record its presented error.")
        }
        if scenario == .stoppedEarly {
            try require(receipt.statusMessage?.contains("stopped early") == true && receipt.returnedManifestStoppedEarly == true, "Stopped-early state was lost after journaling.")
        }
        let screenshot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        screenshot.name = "evidence-finalization-\(scenario.rawValue)"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        app.terminate()

        try validateOwnedDirectory(owned)
        let caseFolder = try caseFolder(for: receipt, under: root)
        let captured = try inspectCase(caseFolder, scenario: scenario, receipt: receipt)
        let destination = try resultFolder(for: scenario)
        try makePrivateDirectory(destination.appendingPathComponent("case", isDirectory: true))
        try makePrivateDirectory(destination.appendingPathComponent("case/snapshots", isDirectory: true))
        var files: [FileReceipt] = []
        for (name, data) in captured.sorted(by: { $0.key < $1.key }) {
            try writeNew(data, to: destination.appendingPathComponent("case/\(name)"))
            files.append(FileReceipt(path: name, bytes: data.count, sha256: hash(data)))
        }
        try writeNew(appReceiptData, to: destination.appendingPathComponent("app-receipt.json"))
        try removeOwnedDirectory(owned)
        ownedDirectory = nil
        try require(try isAbsent(root), "The exact owned acceptance root was not removed.")
        let result = TestReceipt(owner: owner, scenario: scenario, recordID: receipt.recordID, recordOutcome: receipt.recordOutcome, renderedOutcome: renderedOutcome, manifestOutcome: receipt.returnedManifestOutcome, stoppedEarly: receipt.returnedManifestStoppedEarly, copiedFiles: files, ownedRootRemoved: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try writeNew(try encoder.encode(result), to: destination.appendingPathComponent("test-receipt.json"))
    }

    private func inspectAndDismissError(_ app: XCUIApplication, scenario: Scenario, root: URL) throws {
        let sheet = app.descendants(matching: .any)["error-sheet"]
        try require(sheet.waitForExistence(timeout: 10), "The actual finalization error sheet did not appear.")
        let message = app.descendants(matching: .any)["error-message"]
        let recovery = app.descendants(matching: .any)["error-recovery"]
        try require(message.waitForExistence(timeout: 5) && recovery.waitForExistence(timeout: 5), "The native error lacks its message or recovery control.")
        let messageText = try textValue(message)
        let recoveryText = try textValue(recovery)
        switch scenario {
        case .partial:
            try require(messageText.contains("0 failed, 1 unavailable and 0 cancelled"), "Partial coverage was not presented as a real coverage failure.")
        case .failed:
            try require(messageText.contains("Required device identification did not succeed"), "Failed identification was not presented to the user.")
        case .metadataUnwritable:
            try require(messageText.contains("snapshots/device-record.json") && recoveryText.contains(root.path), "Required write failure omitted its artifact or retained case location.")
        case .complete, .stoppedEarly:
            throw AcceptanceFailure(description: "Unexpected error-sheet assertion for a non-error input.")
        }
        let dismiss = app.buttons["error-dismiss"]
        try require(dismiss.waitForExistence(timeout: 5) && dismiss.isHittable, "The native error cannot be dismissed through its stable control.")
        dismiss.click()
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: sheet)
        try require(XCTWaiter.wait(for: [gone], timeout: 5) == .completed, "The error sheet remained after dismissal.")
    }

    private func inspectCase(_ folder: URL, scenario: Scenario, receipt: AppReceipt) throws -> [String: Data] {
        let raw = try boundedData(folder.appendingPathComponent("snapshots/raw.txt"), limit: 1_024)
        try require(raw == rawBytes, "Finalization changed the original acquired-byte fixture.")
        if scenario == .metadataUnwritable {
            try require(try isAbsent(folder.appendingPathComponent("manifest.json")), "Required metadata failure published a completion manifest.")
            try require(try isAbsent(folder.appendingPathComponent("SHA256SUMS")), "Required metadata failure published checksums.")
            try require(try isAbsent(folder.appendingPathComponent("snapshots/device-record.json")), "The denied metadata write produced a device record.")
            try require(try metadata(folder.appendingPathComponent("snapshots")).st_mode & 0o777 == 0o500, "The real permission-denial condition was not retained.")
            try require(try regularFiles(under: folder) == ["snapshots/raw.txt"], "The incomplete case contains unexpected files.")
            return ["snapshots/raw.txt": raw]
        }
        let manifestData = try boundedData(folder.appendingPathComponent("manifest.json"), limit: 65_536)
        let manifest = try JSONDecoder().decode(CaseManifest.self, from: manifestData)
        try require(manifest.outcome == scenario.manifestOutcome && manifest.stoppedEarly == (scenario == .stoppedEarly), "The reopened manifest disagrees with its actual consumer result.")
        try require(manifest.stoppedEarly == receipt.returnedManifestStoppedEarly, "The stopped-early flag changed during finalization.")
        let checksumData = try boundedData(folder.appendingPathComponent("SHA256SUMS"), limit: 16_384)
        guard let checksums = String(data: checksumData, encoding: .utf8) else { throw AcceptanceFailure(description: "The checksum list is not UTF-8.") }
        try require(checksums.hasSuffix("\n"), "The checksum list is incomplete.")
        let expected: Set<String> = ["manifest.json", "snapshots/raw.txt", "snapshots/device-record.json"]
        var files: [String: Data] = ["SHA256SUMS": checksumData]
        var listed: Set<String> = []
        for line in checksums.split(separator: "\n", omittingEmptySubsequences: false).dropLast() {
            let fields = line.components(separatedBy: "  ")
            try require(fields.count == 2, "A checksum row has an invalid shape.")
            let digest = fields[0]
            let name = fields[1]
            try require(digest.count == 64 && digest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }, "A checksum is not lowercase SHA-256.")
            try require(expected.contains(name) && listed.insert(name).inserted, "The checksum list has an unsafe, duplicate or unexpected path.")
            let data = try boundedData(folder.appendingPathComponent(name), limit: 65_536)
            try require(hash(data) == digest, "A finalized file does not match its independently calculated hash.")
            files[name] = data
        }
        try require(listed == expected, "The checksum list omits a required file.")
        try require(try regularFiles(under: folder) == expected.union(["SHA256SUMS"]), "The finalized case contains an unlisted file.")
        return files
    }

    private func caseFolder(for receipt: AppReceipt, under root: URL) throws -> URL {
        let name = receipt.caseRelativePath
        try require(name.hasPrefix("ios-case-") && !name.contains("/") && !name.contains("\\") && !name.contains("\0") && name != "." && name != "..", "The App receipt contains an unsafe case location.")
        let folder = root.appendingPathComponent(name, isDirectory: true)
        let info = try metadata(folder)
        try require(info.st_mode & S_IFMT == S_IFDIR && info.st_uid == getuid() && info.st_mode & 0o777 == 0o700, "The case is not a private owned directory.")
        return folder
    }

    private func resultFolder(for scenario: Scenario) throws -> URL {
        guard let path = ProcessInfo.processInfo.environment["IDT_EVIDENCE_NATIVE_RESULTS"], path.hasPrefix("/") else {
            throw AcceptanceFailure(description: "The hosted result directory is missing.")
        }
        let root = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        let info = try metadata(root)
        try require(root.path == root.resolvingSymlinksInPath().path && info.st_mode & S_IFMT == S_IFDIR && info.st_uid == getuid() && info.st_mode & 0o777 == 0o700, "The hosted result directory is not a canonical private owned directory.")
        let folder = root.appendingPathComponent(scenario.rawValue, isDirectory: true)
        try makePrivateDirectory(folder)
        return folder
    }

    private func validateOwnedDirectory(_ directory: OwnedDirectory) throws {
        let info = try metadata(directory.url)
        try require(directory.url.lastPathComponent == "idt-evidence-native-\(directory.owner)" && info.st_dev == directory.device && info.st_ino == directory.inode && info.st_uid == getuid() && info.st_mode & S_IFMT == S_IFDIR && info.st_mode & 0o777 == 0o700, "The owned acceptance root changed identity or permissions.")
    }

    private func removeOwnedDirectory(_ directory: OwnedDirectory) throws {
        try validateOwnedDirectory(directory)
        var pending = [directory.url]
        var count = 0
        while let folder = pending.popLast() {
            for child in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [], options: []) {
                count += 1
                try require(count <= 32, "The owned fixture contains unexpected cleanup work.")
                let info = try metadata(child)
                try require(info.st_dev == directory.device && info.st_uid == getuid(), "A fixture entry changed owner or filesystem.")
                if info.st_mode & S_IFMT == S_IFDIR {
                    if info.st_mode & 0o777 == 0o500 && child.lastPathComponent == "snapshots" {
                        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: child.path)
                    } else {
                        try require(info.st_mode & 0o777 == 0o700, "A fixture directory has unexpected permissions.")
                    }
                    pending.append(child)
                } else {
                    try require(info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1 && info.st_mode & 0o777 == 0o600, "Cleanup refused a link or unexpected fixture entry.")
                }
            }
        }
        try validateOwnedDirectory(directory)
        try FileManager.default.removeItem(at: directory.url)
        try require(try isAbsent(directory.url), "The exact fixture root remains after cleanup.")
    }

    private func regularFiles(under root: URL) throws -> Set<String> {
        var pending = [root]
        var files: Set<String> = []
        while let folder = pending.popLast() {
            for child in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [], options: []) {
                let info = try metadata(child)
                try require(info.st_uid == getuid(), "A finalized entry has an unexpected owner.")
                if info.st_mode & S_IFMT == S_IFDIR { pending.append(child) }
                else {
                    try require(info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1, "A finalized entry is a link or special file.")
                    files.insert(String(child.path.dropFirst(root.path.count + 1)))
                }
                try require(files.count + pending.count <= 16, "The tiny acceptance fixture contains unexpected entries.")
            }
        }
        return files
    }

    private func boundedData(_ url: URL, limit: Int) throws -> Data {
        let info = try metadata(url)
        try require(info.st_mode & S_IFMT == S_IFREG && info.st_uid == getuid() && info.st_nlink == 1 && info.st_mode & 0o777 == 0o600 && info.st_size > 0 && info.st_size <= limit, "A fixture file is invalid, linked, or outside its size bound.")
        let data = try Data(contentsOf: url)
        try require(data.count == info.st_size, "A fixture file changed while being read.")
        return data
    }

    private func makePrivateDirectory(_ url: URL) throws {
        guard mkdir(url.path, 0o700) == 0 else { throw AcceptanceFailure(description: "Could not create a fresh private fixture directory (errno \(errno)).") }
    }

    private func metadata(_ url: URL) throws -> stat {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw AcceptanceFailure(description: "Could not inspect an owned fixture entry (errno \(errno)).") }
        return info
    }

    private func isAbsent(_ url: URL) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0 { return false }
        guard errno == ENOENT else { throw AcceptanceFailure(description: "Could not verify fixture absence (errno \(errno)).") }
        return true
    }

    private func writeNew(_ data: Data, to url: URL) throws {
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw AcceptanceFailure(description: "Could not create an exclusive acceptance receipt (errno \(errno)).") }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
    }

    private func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func textValue(_ element: XCUIElement) throws -> String {
        try XCTUnwrap(element.value as? String, "The identified native text control must expose a String value.")
    }

    private func waitForTextValue(_ element: XCUIElement, _ text: String) throws {
        try require(element.waitForExistence(timeout: 10), "A required acceptance control is missing.")
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", text), object: element)
        try require(XCTWaiter.wait(for: [expectation], timeout: 10) == .completed, "An acceptance control did not reach its expected state: \(text).")
        try require(try textValue(element) == text, "The identified native text control has an unexpected String value.")
    }

    private func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw AcceptanceFailure(description: message) }
    }
}
