import AppKit
import SwiftUI

struct StartupFailureView: View {
    let message: String

    var body: some View {
        ContentUnavailableView {
            Label("Real Coffee Cannot Start", systemImage: "exclamationmark.triangle.fill")
        } description: {
            Text(message)
        } actions: {
            Button("Quit") {
                NSApplication.shared.terminate(nil)
            }
        }
    }
}
