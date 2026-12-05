import AuthenticationServices
import Foundation
import RealCoffeeKit
import SwiftUI
import UIKit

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

private final class TaskCancellationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?

    func replace(with newTask: Task<Void, Never>?) {
        let previous = lock.withLock {
            let old = task
            task = newTask
            return old
        }
        previous?.cancel()
    }

    func cancel() {
        replace(with: nil)
    }
}

@MainActor
final class CredentialProviderViewController: ASCredentialProviderViewController {
    let viewModel: AutoFillViewModel
    private let activeResponder: any CredentialProviderExtensionResponding
    private let prepareTaskBox = TaskCancellationBox()
    private(set) var prepareTask: Task<Void, Never>?
    private var hostingController: UIHostingController<AutoFillCredentialPickerView>?

    override init(nibName nibNameOrNil: String?, bundle nibBundleOrNil: Bundle?) {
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

    deinit {
        prepareTaskBox.cancel()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let rootView = AutoFillCredentialPickerView(
            viewModel: viewModel,
            responder: activeResponder
        )
        let hostingController = UIHostingController(rootView: rootView)
        addChild(hostingController)
        hostingController.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(hostingController.view)
        NSLayoutConstraint.activate([
            hostingController.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hostingController.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            hostingController.view.topAnchor.constraint(equalTo: view.topAnchor),
            hostingController.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        hostingController.didMove(toParent: self)
        self.hostingController = hostingController
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        cancelPendingTasks()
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
        prepareTaskBox.cancel()
        let responder = activeResponder
        let vm = viewModel
        let task = Task { @MainActor in
            await vm.prepare(
                serviceIdentifiers: serviceIdentifiers,
                requestedRecordId: requestedRecordId,
                responder: responder
            )
        }
        prepareTask = task
        prepareTaskBox.replace(with: task)
    }

    private func cancelPendingTasks() {
        prepareTask?.cancel()
        prepareTask = nil
        prepareTaskBox.cancel()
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
