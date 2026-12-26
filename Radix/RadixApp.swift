import AppKit
import Sparkle
import SwiftUI

@main
@MainActor
enum SektoraLauncher {
    static func main() {
        #if DEBUG
        if ProcessInfo.processInfo.environment["SEKTORA_FIXTURE"] == "1" {
            CleanupFixtureApp.main()
            return
        }
        #endif
        RadixApp.main()
    }
}

struct RadixApp: App {
    @StateObject private var appModel = AppModel()
    @StateObject private var softwareUpdates: SoftwareUpdateModel
    @AppStorage(AppAppearance.storageKey) private var appearance = AppAppearance.system
    @AppStorage(MenuBarHealthPreference.storageKey) private var showsMenuBarHealth = MenuBarHealthPreference.defaultValue
    private let updaterController: SPUStandardUpdaterController
    private let issueReportURL = URL(string: "https://github.com/edgardmello/Sektora/issues/new/choose")

    init() {
        let updaterController = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )
        self.updaterController = updaterController
        _softwareUpdates = StateObject(wrappedValue: SoftwareUpdateModel(updater: updaterController.updater))
    }

    var body: some Scene {
        Window("Sektora", id: "main") {
            ContentView()
                .environmentObject(appModel)
                .frame(minWidth: 1180, maxWidth: .infinity, minHeight: 620, maxHeight: .infinity)
        }
        .onChange(of: appearance, initial: true) { appearance.apply() }
        .onChange(of: showsMenuBarHealth, initial: true) { _, enabled in
            appModel.setMenuBarHealthEnabled(enabled)
        }
        .defaultSize(width: 1480, height: 820)
        .windowResizability(.contentMinSize)
        .commands {
            RadixCommands(
                appModel: appModel,
                scanState: appModel.scanState,
                navigation: appModel.navigation,
                workspaceTour: appModel.workspaceTour
            )

            CommandGroup(after: .appInfo) {
                if softwareUpdates.isUpdateFeedConfigured {
                    CheckForUpdatesView(softwareUpdates: softwareUpdates)
                }
            }

            CommandGroup(after: .help) {
                Button("Report Issue…", systemImage: "flag") {
                    if let issueReportURL {
                        NSWorkspace.shared.open(issueReportURL)
                    }
                }
            }
        }

        Settings {
            SettingsView(softwareUpdates: softwareUpdates)
                .environmentObject(appModel)
        }

        MenuBarExtra(
            "Sektora Health",
            systemImage: "gauge.with.dots.needle.67percent",
            isInserted: $showsMenuBarHealth
        ) {
            MenuBarHealthView(appModel: appModel)
        }
        .menuBarExtraStyle(.window)
    }
}
