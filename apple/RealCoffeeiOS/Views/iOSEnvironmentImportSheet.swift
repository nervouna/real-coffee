import Accessibility
import RealCoffeeKit
import SwiftUI
import UniformTypeIdentifiers

struct iOSEnvironmentImportSheet: View {
    let session: iOSEnvironmentImport
    let onSaved: (FfiVaultItem) -> Void
    @State private var showsFiles = false

    var body: some View {
        Group {
            if session.isCurrent {
                if let source = session.source {
                    iOSItemEditorSheet(store: source.store, mode: session.mode, source: source) { saved in
                        guard session.isCurrent else { return }
                        session.close()
                        onSaved(saved)
                    }
                } else {
                    chooser
                }
            }
        }
        .onDisappear {
            if !session.isPicking, session.source == nil { session.close() }
        }
    }

    private var chooser: some View {
        let request = session.request
        return NavigationStack {
            Form {
                if session.isLoading {
                    Section {
                        ProgressView("Reading text…")
                        Button("Stop Reading") { session.cancelLoad(request) }
                    }
                } else {
                    Section {
                        PasteButton(supportedContentTypes: iOSEnvironmentImport.pasteTypes) { providers in
                            session.paste(providers, request: request)
                        }
                        .accessibilityHint("Opens the pasted text in a new Secure Note.")
                        Button {
                            if session.chooseFile(request) { showsFiles = true }
                        } label: {
                            Label("Choose File", systemImage: "folder")
                        }
                    } header: {
                        Text("Review and edit a single Secure Note before saving.")
                    } footer: {
                        Text("If Files hides names that start with a dot, paste the contents as plain text.")
                    }
                    .disabled(session.isPicking)
                }
                if let failure = session.failure {
                    Section {
                        Text(failure.message)
                            .foregroundStyle(.red)
                            .onAppear { AccessibilityNotification.Announcement(failure.message).post() }
                    }
                }
            }
            .navigationTitle("Import .env")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel, action: session.close)
                }
            }
            .fileImporter(
                isPresented: $showsFiles,
                allowedContentTypes: [.data],
                allowsMultipleSelection: false,
                onCompletion: { result in
                    session.receive(result, request: request)
                },
                onCancellation: { session.cancelPicker(request) }
            )
        }
    }
}
