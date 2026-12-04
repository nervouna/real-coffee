import AppKit
import AuthenticationServices
import Foundation
import RealCoffeeKit
import SwiftUI

@MainActor
private final class LiveExtensionResponder: CredentialProviderExtensionResponding {
    weak var controller: ASCredentialProviderViewController?

    init(controller: ASCredentialProviderViewController? = nil) {
        self.controller = controller
    }

    func completeRequest(withSelectedCredential credential: ASPasswordCredential) {
        controller?.extensionContext.completeRequest(withSelectedCredential: credential, completionHandler: nil)
    }

    func cancelRequest(withError error: Error) {
        controller?.extensionContext.cancelRequest(withError: error)
    }

    func completeExtensionConfigurationRequest() {
        controller?.extensionContext.completeExtensionConfigurationRequest()
    }
}

@MainActor
final class CredentialProviderViewController: ASCredentialProviderViewController {
    let viewModel: AutoFillViewModel
    private let activeResponder: any CredentialProviderExtensionResponding
    private(set) var prepareTask: Task<Void, Never>?

    override init(nibName nibNameOrNil: NSNib.Name?, bundle nibBundleOrNil: Bundle?) {
        let store = Self.makeLiveStore()
        let liveResponder = LiveExtensionResponder()
        self.viewModel = AutoFillViewModel(store: store)
        self.activeResponder = liveResponder
        super.init(nibName: nibNameOrNil, bundle: nibBundleOrNil)
        liveResponder.controller = self
    }

    init(
        viewModel: AutoFillViewModel,
        responder: (any CredentialProviderExtensionResponding)? = nil
    ) {
        self.viewModel = viewModel
        if let responder {
            self.activeResponder = responder
            super.init(nibName: nil, bundle: nil)
        } else {
            let liveResponder = LiveExtensionResponder()
            self.activeResponder = liveResponder
            super.init(nibName: nil, bundle: nil)
            liveResponder.controller = self
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override func loadView() {
        let rootView = AutoFillCredentialPickerView(
            viewModel: viewModel,
            responder: activeResponder
        )
        let hostingView = NSHostingView(rootView: rootView)
        hostingView.frame = NSRect(x: 0, y: 0, width: 420, height: 480)
        view = hostingView
        preferredContentSize = NSSize(width: 420, height: 480)
    }

    override func prepareCredentialList(for serviceIdentifiers: [ASCredentialServiceIdentifier]) {
        startPreparation(serviceIdentifiers: serviceIdentifiers, requestedRecordId: nil)
    }

    override func prepareCredentialList(
        for serviceIdentifiers: [ASCredentialServiceIdentifier],
        requestParameters: ASPasskeyCredentialRequestParameters
    ) {
        prepareCredentialList(for: serviceIdentifiers)
    }

    override func provideCredentialWithoutUserInteraction(for credentialRequest: any ASCredentialRequest) {
        viewModel.provideCredentialWithoutUserInteraction(
            for: credentialRequest,
            responder: activeResponder
        )
    }

    override func prepareInterfaceToProvideCredential(for credentialRequest: any ASCredentialRequest) {
        let passwordIdentity = credentialRequest.credentialIdentity as? ASPasswordCredentialIdentity
        let identifiers = passwordIdentity.map { [$0.serviceIdentifier] } ?? []
        startPreparation(
            serviceIdentifiers: identifiers,
            requestedRecordId: passwordIdentity?.recordIdentifier
        )
    }

    override func prepareInterfaceForExtensionConfiguration() {
        activeResponder.completeExtensionConfigurationRequest()
    }

    private func startPreparation(
        serviceIdentifiers: [ASCredentialServiceIdentifier],
        requestedRecordId: String?
    ) {
        prepareTask?.cancel()
        let responder = activeResponder
        let vm = viewModel
        prepareTask = Task { @MainActor in
            await vm.prepare(
                serviceIdentifiers: serviceIdentifiers,
                requestedRecordId: requestedRecordId,
                responder: responder
            )
        }
    }

    private static func makeLiveStore() -> VaultStore {
        if let liveStore = try? VaultStore.live() {
            return liveStore
        }
        let fallbackDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent(AppEnvironment.defaultApplicationSupportSubdirectory, isDirectory: true)
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("RealCoffee", isDirectory: true)
        let environment = AppEnvironment(
            storagePaths: StoragePaths(baseDirectory: fallbackDir, source: .applicationSupport)
        )
        return VaultStore(
            environment: environment,
            keychainStore: KeychainStore(environment: environment)
        )
    }
}
