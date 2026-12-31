import Foundation
import SwiftUI

enum HelpTopic: String, CaseIterable {
    case overview = "Real Coffee Help"
    case gettingStarted = "Getting Started"
    case chrome = "Google Chrome Guide"
    case autoFill = "AutoFill Guide"
    case acknowledgements = "Acknowledgements"
}

struct HelpWindows: Scene {
    static let helpID = "help"
    static let shortcutsID = "keyboard-shortcuts"

    @Binding var topic: HelpTopic
    let quickAccessShortcut: String

    var body: some Scene {
        Window(Text(verbatim: HelpTopic.overview.rawValue), id: Self.helpID) {
            HelpView(topic: $topic)
        }
        .defaultSize(width: 480, height: 400)

        Window("Keyboard Shortcuts", id: Self.shortcutsID) {
            KeyboardShortcutsView(quickAccessShortcut: quickAccessShortcut)
        }
        .defaultSize(width: 480, height: 620)
    }
}

struct HelpMenu: View {
    struct ProjectLink {
        let title: String
        let url: URL
    }

    static var links: [ProjectLink] {
        guard let repository = URL(string: "https://github.com/nervouna/real-coffee") else { return [] }
        let issue = repository.appending(path: "issues/new")
        let bug = URLQueryItem(name: "labels", value: "bug")
        let feature = URLQueryItem(name: "labels", value: "enhancement")
        return [
            ProjectLink(title: "Real Coffee on GitHub", url: repository),
            ProjectLink(title: "Release Notes", url: repository.appending(path: "releases")),
            ProjectLink(title: "Report an Issue", url: issue.appending(queryItems: [bug])),
            ProjectLink(title: "Request a Feature", url: issue.appending(queryItems: [feature])),
        ]
    }

    @Binding var topic: HelpTopic
    let openWindow: @MainActor (String) -> Void

    var body: some View {
        destination(.overview)
        Button("Keyboard Shortcuts") { openWindow(HelpWindows.shortcutsID) }
        Divider()
        destination(.gettingStarted)
        destination(.chrome)
        destination(.autoFill)
        Divider()
        ForEach(Self.links, id: \.url) { link in
            Link(link.title, destination: link.url)
        }
        Divider()
        destination(.acknowledgements)
    }

    private func destination(_ destination: HelpTopic) -> some View {
        Button(destination.rawValue) {
            topic = destination
            openWindow(HelpWindows.helpID)
        }
    }
}

struct HelpView: View {
    @Binding var topic: HelpTopic

    var body: some View {
        VStack(spacing: 0) {
            Picker("Help topic", selection: $topic) {
                ForEach(HelpTopic.allCases, id: \.self) { choice in
                    Text(choice.rawValue).tag(choice)
                }
            }
            .pickerStyle(.menu)
            .padding()
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    article
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(22)
            }
            .id(topic)
        }
        .frame(minWidth: 380, minHeight: 300)
    }

    @ViewBuilder
    private var article: some View {
        switch topic {
        case .overview:
            heading("What would you like to do?")
            Button("Sign in and find an item") { topic = .gettingStarted }
            Button("Connect Google Chrome") { topic = .chrome }
            Button("Fill passwords in Mac apps") { topic = .autoFill }
            Text("For a list of shortcuts, choose **Help > Keyboard Shortcuts**.")
        case .gettingStarted:
            heading("Sign in and find an item")
            step(1, "In the main window, fill in all three fields for an existing Vaultwarden or Bitwarden account.")
            step(2, "Check **Server URL** and **Email**, then choose **Sign In**. Complete **Two-Factor Verification** if prompted.")
            step(3, "Choose **Edit > Find in Vault**. Search by name and select an item.")
            step(4, "If the details are hidden, choose **View > Show Details**.")
            Text("When you finish, choose **Vault > Lock Vault**.")
        case .chrome:
            heading("Connect the bundled extension")
            Text("The desktop bridge supports Google Chrome only.")
            step(1, "Sign in to Real Coffee. In **Settings > Browser Bridge**, choose **Install Host Manifest**.")
            step(2, "Check for Google Chrome under **Installed browsers**. Next to **Extension folder**, click **Reveal in Finder**.")
            step(3, "In Chrome, type `chrome://extensions` in the address bar. Turn on **Developer mode** and click **Load unpacked**.")
            step(4, "Select the **ChromeExtension** folder. Open Real Coffee from Chrome’s **Extensions** menu.")
            Text("To use only the Mac app’s account, choose **Settings > Transport > Desktop Bridge only** in the extension.")
        case .autoFill:
            heading("Fill passwords in Mac apps")
            step(1, "Sign in to Real Coffee. In **System Settings**, open **General > AutoFill & Passwords**.")
            Text("If your macOS version uses a different layout, search System Settings for AutoFill.")
            step(2, "Turn on **AutoFill Passwords and Passkeys** and enable **Real Coffee AutoFill** as a provider.")
            step(3, "Select a sign-in field in a supported app or website. Choose a suggested login and unlock if prompted.")
        case .acknowledgements:
            heading("Acknowledgements")
            Text("Thanks to the people who build and maintain these open source projects.")
            Text("**Sparkle** checks for updates and installs new versions of the Mac app.")
            Text("**UniFFI** connects the Swift app to Real Coffee’s shared Rust core.")
        }
    }

    private func heading(_ title: String) -> some View {
        Text(title)
            .font(.title2.weight(.semibold))
            .accessibilityAddTraits(.isHeader)
    }

    private func step(_ number: Int, _ instruction: LocalizedStringKey) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(number).").fontWeight(.medium)
            Text(instruction)
        }
        .accessibilityElement(children: .combine)
    }
}
