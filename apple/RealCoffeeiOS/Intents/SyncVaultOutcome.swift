import AppIntents
import Foundation
import RealCoffeeKit
import Security

@MainActor
protocol VaultRefreshing {
    func refreshIfChanged() async throws -> Bool
}

extension VaultStore: VaultRefreshing {}

enum SyncVaultOutcome: Equatable {
    case upToDate
    case synced

    var message: LocalizedStringResource {
        switch self {
        case .upToDate: "Your vault is already up to date."
        case .synced: "Your vault is synced."
        }
    }
}

enum SyncVaultFailure: Error, Equatable, CustomLocalizedStringResourceConvertible {
    case signedOut
    case deviceLocked
    case unreachable
    case busy
    case failed

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .signedOut: "Real Coffee is signed out. Open the app and sign in first."
        case .deviceLocked: "The device is locked. Unlock it and run the action again."
        case .unreachable: "The server cannot be reached. Try again when you are online."
        case .busy: "A sync is already running."
        case .failed: "The vault could not be synced."
        }
    }

    init(_ error: any Error) {
        switch error {
        case let failure as SyncVaultFailure:
            self = failure
        case FfiError.SignedOut, VaultStoreError.notSignedIn:
            self = .signedOut
        case KeychainStoreError.interactionNotAllowed,
             KeychainStoreError.osStatus(errSecInteractionNotAllowed):
            self = .deviceLocked
        case FfiError.Network:
            self = .unreachable
        case VaultStoreError.syncAlreadyInProgress:
            self = .busy
        default:
            self = .failed
        }
    }
}

enum SyncVaultRunner {
    @MainActor
    static func run(_ store: some VaultRefreshing) async throws -> SyncVaultOutcome {
        do {
            return try await store.refreshIfChanged() ? .synced : .upToDate
        } catch {
            throw SyncVaultFailure(error)
        }
    }
}

@MainActor
enum SharedLiveVaultStore {
    static let live = VaultStore.liveOrUnavailable()
}
