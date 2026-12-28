import AppKit
import Foundation
import RealCoffeeKit
import SwiftUI

@main
struct RealCoffeeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.openWindow) private var openWindow
    @State private var store: VaultStore
    @State private var startupFailure: String?
    @State private var authViewModel = AuthViewModel()
    @State private var splitViewModel: VaultSplitViewModel
    @State private var hotkeyManager: GlobalHotkeyManager
    @State private var quickAccessViewModel = QuickAccessViewModel()
    @State private var quickAccessController: QuickAccessPanelController?
    @State private var largeTypeController: LargeTypeWindowController?
    @State private var appUpdater: AppUpdater
    @State private var keyHandoffListener: KeyHandoffListener? = nil
    private let isRunningUnitTests: Bool

    init() {
        let runningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        self.isRunningUnitTests = runningTests

        let resolvedStore: VaultStore
        let resolvedDefaults: UserDefaults
        var failure: String?
        if runningTests {
            let tempRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("realcoffee-testhost-\(UUID().uuidString)", isDirectory: true)
            let environment = AppEnvironment(
                keychainService: "io.damao.realcoffee.testhost",
                storagePaths: StoragePaths(baseDirectory: tempRoot, source: .custom)
            )
            resolvedStore = VaultStore(
                environment: environment,
                keychainStore: KeychainStore(environment: environment)
            )
            resolvedDefaults = UserDefaults(suiteName: "io.damao.realcoffee.testhost") ?? .standard
        } else {
            let live = VaultStore.liveOrUnavailable()
            resolvedStore = live.store
            live.store.automaticSyncEnabled = true
            resolvedDefaults = live.store.userDefaults ?? .standard
            failure = live.configurationFailure
            if failure == nil {
                _keyHandoffListener = State(initialValue: KeyHandoffAppLink.live(store: live.store))
            }
        }

        _startupFailure = State(initialValue: failure)
        _store = State(initialValue: resolvedStore)
        _splitViewModel = State(initialValue: VaultSplitViewModel(userDefaults: resolvedDefaults))
        _hotkeyManager = State(initialValue: GlobalHotkeyManager(userDefaults: resolvedDefaults))
        _appUpdater = State(initialValue: AppUpdater(shouldStart: UpdaterStartPolicy.shouldStartForCurrentProcess()))
    }

    var body: some Scene {
        Window("Real Coffee", id: "main") {
            Group {
                if let startupFailure {
                    StartupFailureView(message: startupFailure)
                } else {
                    RootView(
                        store: store,
                        authViewModel: authViewModel,
                        splitViewModel: splitViewModel
                    )
                }
            }
            .frame(minWidth: 780, minHeight: 520)
            .task {
                guard startupFailure == nil else {
                    return
                }
                if appDelegate.lifecycleCoordinator == nil {
                    appDelegate.lifecycleCoordinator = AppLifecycleCoordinator(
                        store: store,
                        authViewModel: authViewModel
                    )
                }
                guard !isRunningUnitTests else {
                    return
                }
                if largeTypeController == nil {
                    largeTypeController = LargeTypeWindowController(store: store, viewModel: splitViewModel)
                }
                if quickAccessController == nil {
                    quickAccessViewModel.onOpenMainWindow = {
                        openWindow(id: "main")
                        NSApp.activate()
                    }
                    quickAccessViewModel.onOpenInMainWindow = { itemId in
                        splitViewModel.openItemFromQuickAccess(id: itemId, in: store)
                        openWindow(id: "main")
                        NSApp.activate()
                    }
                    let controller = QuickAccessPanelController(
                        store: store,
                        viewModel: quickAccessViewModel
                    )
                    quickAccessController = controller
                    hotkeyManager.start { [weak controller] in
                        controller?.toggle()
                    }
                }
                Task.detached(priority: .utility) {
                    ExtensionFolder.refreshAtLaunch()
                }
                LaunchManifestMigration.run(policy: StorageFallbackPolicy.bundleDefault) {
                    BundledNativeMessagingHost.migrateInstalledManifests()
                }
                try? await store.bootstrap()
                authViewModel.syncFromStore(store)
                await appDelegate.lifecycleCoordinator?.startAutomaticBiometricUnlock()
            }
        }
        .defaultSize(width: 980, height: 640)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") {
                    appUpdater.checkForUpdates()
                }
                .disabled(!appUpdater.canCheckForUpdates)
            }

            CommandGroup(replacing: .newItem) {
                Button("New Login") {
                    splitViewModel.presentedEditorMode = .create(.login)
                }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(store.status != .unlocked)
            }

            CommandGroup(after: .textEditing) {
                Button("Find in Vault") {
                    splitViewModel.requestSearchFocus()
                }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(store.status != .unlocked)
            }

            CommandMenu("Vault") {
                Button("Sync Vault") {
                    Task {
                        await splitViewModel.sync(store: store)
                    }
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(store.status != .unlocked || store.syncInProgress)

                Button("Password Generator") {
                    splitViewModel.isGeneratorPresented = true
                }
                .keyboardShortcut("g", modifiers: .command)
                .disabled(store.status != .unlocked)

                let showPassword = splitViewModel.selectedItemId.flatMap { id in
                    VaultDetailAccess(store: store, model: splitViewModel, id: id)?.largeTypeAction("password")
                }
                Button("Show in Large Type") { showPassword?() }
                    .keyboardShortcut("l", modifiers: [.command, .option])
                    .disabled(showPassword == nil)

                Divider()

                Button("Lock Vault") {
                    Task {
                        try? await store.lock()
                    }
                }
                .keyboardShortcut("l", modifiers: .command)
                .disabled(store.status != .unlocked)
            }
        }

        Settings {
            if let startupFailure {
                StartupFailureView(message: startupFailure)
            } else {
                SettingsView(store: store, hotkeyManager: hotkeyManager, splitViewModel: splitViewModel)
            }
        }
    }
}
