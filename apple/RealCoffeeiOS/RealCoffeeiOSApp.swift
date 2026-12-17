import Foundation
import RealCoffeeKit
import SwiftUI

@main
struct RealCoffeeiOSApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var store: VaultStore
    @State private var startupFailure: String?
    @State private var authViewModel = AuthViewModel()
    @State private var splitViewModel = VaultSplitViewModel()
    @State private var lifecycleCoordinator: iOSAppLifecycleCoordinator
    @State private var clipboardBanner = ClipboardBannerController()
    private let userDefaults: UserDefaults
    private let isRunningUnitTests: Bool

    init() {
        let runningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        self.isRunningUnitTests = runningTests

        let resolvedStore: VaultStore
        let resolvedDefaults: UserDefaults
        var failure: String?
        if runningTests {
            let tempRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("realcoffee-iostesthost-\(UUID().uuidString)", isDirectory: true)
            let environment = AppEnvironment(
                keychainService: "io.damao.realcoffee.iostesthost",
                storagePaths: StoragePaths(baseDirectory: tempRoot, source: .custom)
            )
            resolvedStore = VaultStore(
                environment: environment,
                keychainStore: KeychainStore(environment: environment)
            )
            resolvedDefaults = UserDefaults(suiteName: "io.damao.realcoffee.iostesthost") ?? .standard
        } else {
            let live = VaultStore.liveOrUnavailable()
            resolvedStore = live.store
            live.store.automaticSyncEnabled = true
            resolvedDefaults = live.store.userDefaults ?? .standard
            failure = live.configurationFailure
        }

        _startupFailure = State(initialValue: failure)
        self.userDefaults = resolvedDefaults
        _store = State(initialValue: resolvedStore)
        _lifecycleCoordinator = State(
            initialValue: iOSAppLifecycleCoordinator(
                store: resolvedStore,
                userDefaults: resolvedDefaults
            )
        )
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if let startupFailure {
                    iOSStartupFailureView(message: startupFailure)
                } else {
                    iOSRootView(
                        store: store,
                        authViewModel: authViewModel,
                        splitViewModel: splitViewModel,
                        lifecycleCoordinator: lifecycleCoordinator,
                        clipboardBanner: clipboardBanner,
                        userDefaults: userDefaults
                    )
                }
            }
            .task {
                guard !isRunningUnitTests, startupFailure == nil else {
                    return
                }
                authViewModel.loadRememberedAccount(from: userDefaults)
                try? await store.bootstrap()
                authViewModel.syncFromStore(store)
                await lifecycleCoordinator.triggerAutoBiometricUnlockIfActive(authViewModel: authViewModel)
            }
            .onChange(of: scenePhase, initial: true) { oldPhase, newPhase in
                guard !isRunningUnitTests else {
                    return
                }
                Task {
                    if oldPhase == newPhase {
                        await lifecycleCoordinator.handleInitialScenePhase(
                            newPhase,
                            authViewModel: authViewModel
                        )
                    } else {
                        await lifecycleCoordinator.handleScenePhaseChange(
                            newPhase,
                            authViewModel: authViewModel
                        )
                    }
                }
            }
        }
    }
}
