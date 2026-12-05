import SwiftUI

struct iOSStartupFailureView: View {
    let message: String

    var body: some View {
        ContentUnavailableView {
            Label("Real Coffee Cannot Start", systemImage: "exclamationmark.triangle.fill")
        } description: {
            Text(message)
        }
    }
}
