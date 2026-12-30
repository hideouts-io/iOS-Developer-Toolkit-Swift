import SwiftUI
import ToolkitCore
import ToolkitFeatures

@main
struct IOSDeveloperToolkitApp: App {
    @State private var model = AppModel()
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        WindowGroup(ToolkitVersion.applicationName, id: "main") {
            ContentView()
                .environment(model)
                .frame(minWidth: 900, minHeight: 560)
                .onAppear {
                    delegate.model = model
                    model.start()
                    ScreenshotHarness.runIfRequested(model: model)
                }
        }
        // Fits a 13-inch MacBook Air (1280×800 points) with room for the Dock and menu bar.
        .defaultSize(width: 1180, height: 700)
        .windowResizability(.contentMinSize)
        .commands {
            SidebarCommands()
            ToolkitCommands(model: model)
        }

        WindowGroup("Live Log", id: "log-window", for: UUID.self) { $sessionID in
            if let sessionID, let session = model.logs.sessions.first(where: { $0.id == sessionID }) {
                LogSessionView(session: session)
                    .environment(model)
                    .frame(minWidth: 640, minHeight: 400)
            } else {
                ContentUnavailableView("Log Closed", systemImage: "text.alignleft", description: Text("This log window's capture is no longer open."))
            }
        }
        .defaultSize(width: 900, height: 600)

        Window("Diagnostic Log", id: "diagnostic-log") {
            DiagnosticLogView()
                .environment(model)
                .frame(minWidth: 640, minHeight: 360)
        }
        .defaultSize(width: 860, height: 520)

        Settings {
            SettingsView()
                .environment(model)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?
    @MainActor private var terminationTask: Task<Void, Never>?
    @MainActor private var isConfirmingTermination = false
    @MainActor private var isReadyToTerminate = false

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        MainActor.assumeIsolated {
            let critical = model?.firmware.terminationBlocked == true
            if critical { explainFirmwareWriting() }
            return FirmwareTerminationPolicy.terminateAfterLastWindowClosed(critical: critical)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            guard let model else { return .terminateNow }
            guard !isConfirmingTermination else { return .terminateCancel }
            if isReadyToTerminate {
                isReadyToTerminate = false
                isConfirmingTermination = true
                defer { isConfirmingTermination = false }
                return finishReadyTermination(model)
            }
            guard terminationTask == nil else { return .terminateCancel }
            isConfirmingTermination = true
            defer { isConfirmingTermination = false }
            let busy = !model.operations.isEmpty || model.firmware.isInstalling || model.logs.sessions.contains { $0.state.isActive }
            let decision = FirmwareTerminationPolicy.decision(critical: model.firmware.terminationBlocked, busy: busy)
            if decision == .deny {
                explainFirmwareWriting()
                return .terminateCancel
            }
            if decision == .confirm {
                let alert = NSAlert()
                alert.messageText = "Operations are still running"
                alert.informativeText = "Quitting stops them. Live log captures are saved and finalized; backups and evidence collections that are still running will be incomplete."
                if model.firmware.isInstalling {
                    alert.informativeText += " Cancelling firmware installation before writing can leave an incomplete operation and may require another install. Quit becomes unavailable once firmware writing starts."
                }
                alert.addButton(withTitle: "Quit Anyway")
                alert.addButton(withTitle: "Cancel")
                guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
            }
            // A modal alert runs a nested event loop. Writing may have started while it was open.
            guard !model.firmware.terminationBlocked else {
                explainFirmwareWriting()
                return .terminateCancel
            }
            if !model.firmware.isInstalling, !model.location.needsTerminationCleanup {
                return finishReadyTermination(model)
            }
            // Refuse new location writes before any firmware or cleanup await can yield.
            model.location.beginTermination()
            terminationTask = Task { @MainActor in
                let ready = await self.prepareTermination(model)
                self.terminationTask = nil
                guard ready else {
                    model.location.cancelTermination()
                    return
                }
                self.isReadyToTerminate = true
                sender.terminate(nil)
            }
            // AppKit's terminate-later modal loop can block MainActor tasks. Cancel this
            // request, finish owned work on the normal loop, then request synchronous quit.
            return .terminateCancel
        }
    }

    @MainActor
    private func explainFirmwareWriting() {
        let alert = NSAlert()
        alert.messageText = "Firmware is being written"
        alert.informativeText = "Normal application termination is disabled until the installer exits. Keep this Mac powered and the device connected. This protection cannot prevent Force Quit, power loss or cable removal."
        alert.addButton(withTitle: "Keep Running")
        alert.runModal()
    }

    @MainActor
    private func prepareTermination(_ model: AppModel) async -> Bool {
        guard !model.firmware.terminationBlocked else {
            explainFirmwareWriting()
            return false
        }
        if model.firmware.isInstalling, !(await model.firmware.cancelForTermination()) {
            explainFirmwareWriting()
            return false
        }
        guard !model.firmware.terminationBlocked else {
            explainFirmwareWriting()
            return false
        }
        guard await model.location.clearAllForTermination(app: model) else {
            showLocationCleanupFailureWithoutWindow(model)
            return false
        }
        guard !model.firmware.terminationBlocked else {
            explainFirmwareWriting()
            return false
        }
        // A new pre-writing installation may have started while location cleanup awaited I/O.
        if model.firmware.isInstalling, !(await model.firmware.cancelForTermination()) {
            explainFirmwareWriting()
            return false
        }
        guard !model.firmware.terminationBlocked else {
            explainFirmwareWriting()
            return false
        }
        guard !model.firmware.isInstalling else {
            model.present(ToolkitError(.invalidInput, message: "A firmware installation started while quitting was waiting. The app will remain open.", recovery: "Wait for the installation to finish, then try quitting again.", technicalDetail: nil))
            return false
        }
        return true
    }

    @MainActor
    private func finishReadyTermination(_ model: AppModel) -> NSApplication.TerminateReply {
        guard !model.firmware.terminationBlocked else {
            model.location.cancelTermination()
            explainFirmwareWriting()
            return .terminateCancel
        }
        guard !model.firmware.isInstalling else {
            model.location.cancelTermination()
            model.present(ToolkitError(.invalidInput, message: "A firmware installation started before quitting completed. The app will remain open.", recovery: "Wait for the installation to finish, then try quitting again.", technicalDetail: nil))
            return .terminateCancel
        }
        guard !model.location.needsTerminationCleanup else {
            model.location.cancelTermination()
            model.present(ToolkitError(.invalidInput, message: "Location cleanup is still pending. The app will remain open.", recovery: "Wait for the location operation to settle and clear each retained target, then try quitting again.", technicalDetail: nil))
            return .terminateCancel
        }
        model.stop()
        return .terminateNow
    }

    @MainActor
    private func showLocationCleanupFailureWithoutWindow(_ model: AppModel) {
        guard !NSApp.windows.contains(where: { $0.isVisible && $0.contentView != nil }),
              let error = model.presentedError else { return }
        let alert = NSAlert()
        alert.messageText = error.title
        alert.informativeText = [error.message, error.recovery].compactMap { $0 }.joined(separator: "\n\n")
        alert.addButton(withTitle: "Keep Running")
        alert.runModal()
    }
}

struct ToolkitCommands: Commands {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Create Support Bundle…") { SupportBundleExporter.export(model: model) }
        }
        CommandMenu("Device") {
            Button("Refresh Devices") { Task { await model.refreshDevices() } }
                .keyboardShortcut("r", modifiers: .command)
            Button("Run Readiness Check") {
                if let device = model.selectedDevice {
                    model.workspace = .readiness
                    Task { await model.runReadiness(for: device) }
                }
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(model.selectedDevice == nil)
            Divider()
            Button("Reconnect a Device…") { model.isReconnectGuidePresented = true }
            Button("Developer Mode Guide") { model.isDeveloperModeGuidePresented = true }
            Toggle("Demo Mode", isOn: Binding(get: { model.demoMode }, set: { model.demoMode = $0 }))
        }
        CommandGroup(after: .sidebar) {
            Button("Command Palette…") { model.isCommandPalettePresented = true }
                .keyboardShortcut("k", modifiers: .command)
            Divider()
            Button("Previous Workspace") { model.workspace = model.workspace.previous }
                .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
            Button("Next Workspace") { model.workspace = model.workspace.next }
                .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
            Divider()
            ForEach(Array(Workspace.numbered.enumerated()), id: \.element) { index, workspace in
                Button(workspace.title) { model.workspace = workspace }
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
            }
        }
        CommandGroup(after: .help) {
            Button("Keyboard Shortcuts") { model.isShortcutReferencePresented = true }
                .keyboardShortcut("/", modifiers: .command)
            Button("Diagnostic Log") { openWindow(id: "diagnostic-log") }
            Button("Scope & Safety") { model.workspace = .safety }
        }
    }
}
