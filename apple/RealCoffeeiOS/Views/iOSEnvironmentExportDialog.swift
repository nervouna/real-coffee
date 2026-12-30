import SwiftUI
import UniformTypeIdentifiers

struct iOSEnvironmentExportDialog: ViewModifier {
    @Bindable var export: iOSEnvironmentExport
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        let warning = export.warning
        let request = export.request
        let document = export.document
        content
            .alert(
                "Export .env?",
                isPresented: Binding(
                    get: { warning != nil && export.warning == warning },
                    set: { shown in
                        if !shown, let warning { export.dismissWarning(warning) }
                    }
                ),
                presenting: warning
            ) { id in
                Button("Continue to Files", role: .destructive) { export.confirm(id) }
                Button("Cancel", role: .cancel) { export.cancel(id) }
            } message: { _ in
                Text("All variables will be saved in plaintext, including those hidden by your search. Choose a private location in Files.")
            }
            .fileExporter(
                isPresented: Binding(
                    get: { document != nil && export.document?.request == request },
                    set: { shown in
                        if !shown, let document { export.dismissPicker(document.request) }
                    }
                ),
                item: document,
                contentTypes: [iOSEnvironmentExport.Document.contentType],
                defaultFilename: ".env",
                onCompletion: { result in
                    if let request { export.finish(result, request: request) }
                },
                onCancellation: {
                    if let request { export.cancel(request) }
                }
            )
            .alert("Couldn’t export .env", isPresented: $export.showsFailure) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Try a different name or location. Some locations don’t accept names starting with a dot.")
            }
            .onChange(of: export.isExpired) { _, expired in
                if expired { export.close() }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background { export.close() }
            }
            .onDisappear { export.close() }
    }
}
