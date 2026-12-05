import Foundation
import RealCoffeeKit
import SwiftUI

@main
struct RealCoffeeiOSApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var store: VaultStore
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
        if runningTests {
            let tempRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("realcoffee-iostesthost-\(UUID().uuidString)", isDirectory: true)
            let environment = AppEnvironment(
                keychainService: "com.nervouna.realcoffee.iostesthost",
                storagePaths: StoragePaths(baseDirectory: tempRoot, source: .custom)
            )
            resolvedStore = VaultStore(
                environment: environment,
                keychainStore: KeychainStore(environment: environment)
            )
            resolvedDefaults = UserDefaults(suiteName: "com.nervouna.realcoffee.iostesthost") ?? .standard
        } else if let liveStore = try? VaultStore.live() {
            resolvedStore = liveStore
            resolvedDefaults = liveStore.environment.sharedUserDefaults()
        } else {
            let fallbackDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
                .first?
                .appendingPathComponent("RealCoffee", isDirectory: true)
                ?? FileManager.default.temporaryDirectory.appendingPathComponent("RealCoffee", isDirectory: true)
            let environment = AppEnvironment(
                storagePaths: StoragePaths(baseDirectory: fallbackDir, source: .applicationSupport)
            )
            resolvedStore = VaultStore(
                environment: environment,
                keychainStore: KeychainStore(environment: environment)
            )
            resolvedDefaults = environment.sharedUserDefaults()
        }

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
            iOSRootView(
                store: store,
                authViewModel: authViewModel,
                splitViewModel: splitViewModel,
                lifecycleCoordinator: lifecycleCoordinator,
                clipboardBanner: clipboardBanner,
                userDefaults: userDefaults
            )
            .task {
                guard !isRunningUnitTests else {
                    return
                }
                authViewModel.loadRememberedAccount(from: userDefaults)
                try? await store.bootstrap()
                authViewModel.syncFromStore(store)
                if store.status == .locked {
                    await authViewModel.triggerAutoBiometricUnlockIfNeeded(store: store)
                }
            }
            .onChange(of: scenePhase) { _, newPhase in
                guard !isRunningUnitTests else {
                    return
                }
                Task {
                    await lifecycleCoordinator.handleScenePhaseChange(
                        newPhase,
                        authViewModel: authViewModel
                    )
                }
            }
        }
    }
}
