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

    func completeAssertionRequest(using credential: ASPasskeyAssertionCredential) {
        controller?.extensionContext.completeAssertionRequest(using: credential, completionHandler: nil)
    }

    func completeRegistrationRequest(using credential: ASPasskeyRegistrationCredential) {
        controller?.extensionContext.completeRegistrationRequest(using: credential, completionHandler: nil)
    }

    @available(iOS 18.0, *)
    func completeOneTimeCodeRequest(using credential: ASOneTimeCodeCredential) {
        controller?.extensionContext.completeOneTimeCodeRequest(using: credential, completionHandler: nil)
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
    private(set) var assertionTask: Task<Void, Never>?
    private var hostingController: UIHostingController<AutoFillCredentialPickerView>?

    override init(nibName nibNameOrNil: String?, bundle nibBundleOrNil: Bundle?) {
        let live = VaultStore.liveOrUnavailable()
        let liveResponder = LiveExtensionResponder()
        self.viewModel = AutoFillViewModel(
            store: live.store,
            configurationFailure: live.configurationFailure
        )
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
        startPreparation(serviceIdentifiers: serviceIdentifiers)
    }

    override func prepareCredentialList(
        for serviceIdentifiers: [ASCredentialServiceIdentifier],
        requestParameters: ASPasskeyCredentialRequestParameters
    ) {
        startPreparation(
            serviceIdentifiers: serviceIdentifiers,
            passkeyParameters: AutoFillPasskeyRequestParameters(requestParameters)
        )
    }

    @available(iOS 18.0, *)
    override func prepareOneTimeCodeCredentialList(for serviceIdentifiers: [ASCredentialServiceIdentifier]) {
        startPreparation(serviceIdentifiers: serviceIdentifiers, oneTimeCodeTarget: .list)
    }

    override func provideCredentialWithoutUserInteraction(for credentialRequest: any ASCredentialRequest) {
        assertionTask?.cancel()
        assertionTask = viewModel.provideCredentialWithoutUserInteraction(
            for: credentialRequest,
            responder: activeResponder
        )
    }

    override func prepareInterfaceToProvideCredential(for credentialRequest: any ASCredentialRequest) {
        if credentialRequest.type == .password,
           let passwordIdentity = credentialRequest.credentialIdentity as? ASPasswordCredentialIdentity {
            startPreparation(
                serviceIdentifiers: [passwordIdentity.serviceIdentifier],
                requestedRecordId: passwordIdentity.recordIdentifier
            )
            return
        }

        if credentialRequest.type == .passkeyAssertion,
           let passkeyRequest = credentialRequest as? ASPasskeyCredentialRequest,
           let passkeyIdentity = passkeyRequest.credentialIdentity as? ASPasskeyCredentialIdentity {
            let serviceIdentifier = ASCredentialServiceIdentifier(
                identifier: passkeyIdentity.relyingPartyIdentifier,
                type: .domain
            )
            startPreparation(
                serviceIdentifiers: [serviceIdentifier],
                passkeyAssertionRequest: passkeyRequest
            )
            return
        }

        if #available(iOS 18.0, *),
           credentialRequest.type == .oneTimeCode,
           let oneTimeCodeIdentity = credentialRequest.credentialIdentity as? ASOneTimeCodeCredentialIdentity {
            startPreparation(
                serviceIdentifiers: [oneTimeCodeIdentity.serviceIdentifier],
                oneTimeCodeTarget: .record(oneTimeCodeIdentity.recordIdentifier)
            )
            return
        }

        activeResponder.cancelRequest(
            withError: NSError(
                domain: ASExtensionErrorDomain,
                code: ASExtensionError.failed.rawValue
            )
        )
    }

    override func prepareInterface(forPasskeyRegistration registrationRequest: any ASCredentialRequest) {
        guard let passkeyRequest = registrationRequest as? ASPasskeyCredentialRequest,
              let passkeyIdentity = passkeyRequest.credentialIdentity as? ASPasskeyCredentialIdentity
        else {
            activeResponder.cancelRequest(
                withError: NSError(
                    domain: ASExtensionErrorDomain,
                    code: ASExtensionError.failed.rawValue
                )
            )
            return
        }

        let serviceIdentifier = ASCredentialServiceIdentifier(
            identifier: passkeyIdentity.relyingPartyIdentifier,
            type: .domain
        )
        startPreparation(
            serviceIdentifiers: [serviceIdentifier],
            passkeyRegistrationRequest: passkeyRequest
        )
    }

    override func prepareInterfaceForExtensionConfiguration() {
        activeResponder.completeExtensionConfigurationRequest()
    }

    private func startPreparation(
        serviceIdentifiers: [ASCredentialServiceIdentifier],
        requestedRecordId: String? = nil,
        passkeyParameters: AutoFillPasskeyRequestParameters? = nil,
        passkeyAssertionRequest: ASPasskeyCredentialRequest? = nil,
        passkeyRegistrationRequest: ASPasskeyCredentialRequest? = nil,
        oneTimeCodeTarget: AutoFillOneTimeCodeTarget? = nil
    ) {
        prepareTaskBox.cancel()
        let responder = activeResponder
        let vm = viewModel
        let task = Task { @MainActor in
            await vm.prepare(
                serviceIdentifiers: serviceIdentifiers,
                requestedRecordId: requestedRecordId,
                passkeyParameters: passkeyParameters,
                passkeyAssertionRequest: passkeyAssertionRequest,
                passkeyRegistrationRequest: passkeyRegistrationRequest,
                oneTimeCodeTarget: oneTimeCodeTarget,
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
        viewModel.abandonPendingCompletions()
    }
}
