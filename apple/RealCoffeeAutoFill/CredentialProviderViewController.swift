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

    func completeAssertionRequest(using credential: ASPasskeyAssertionCredential) {
        controller?.extensionContext.completeAssertionRequest(using: credential, completionHandler: nil)
    }

    func completeRegistrationRequest(using credential: ASPasskeyRegistrationCredential) {
        controller?.extensionContext.completeRegistrationRequest(using: credential, completionHandler: nil)
    }

    @available(macOS 15.0, *)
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

@MainActor
final class CredentialProviderViewController: ASCredentialProviderViewController {
    let viewModel: AutoFillViewModel
    private let activeResponder: any CredentialProviderExtensionResponding
    private(set) var prepareTask: Task<Void, Never>?
    private(set) var assertionTask: Task<Void, Never>?

    override init(nibName nibNameOrNil: NSNib.Name?, bundle nibBundleOrNil: Bundle?) {
        let live = VaultStore.liveOrUnavailable()
        let liveResponder = LiveExtensionResponder()
        self.viewModel = AutoFillViewModel(
            store: live.store,
            configurationFailure: live.configurationFailure,
            appKeyLink: KeyHandoffHostLink.live(store: live.store)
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

    @available(macOS 15.0, *)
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

        if #available(macOS 15.0, *),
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
        prepareTask?.cancel()
        let responder = activeResponder
        let vm = viewModel
        prepareTask = Task { @MainActor in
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
    }
}
