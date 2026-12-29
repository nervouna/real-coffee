import Darwin
import Foundation

struct MenuEvidence {
    enum Front: String, Codable {
        case main, editor, trash, folder, settings, outside
    }

    enum Items: String, Codable {
        case initial, favorite, ready, trashed, locked, other
    }

    enum Screen: String, Codable {
        case windowed, entered, exited
    }

    enum ScreenCommand: String, Codable {
        case inactive, unsupported, missing, ambiguous, disabled, wrongAction, wrongTarget, wrongTitle, enter, exit

        static let enterTitle = "Enter Full Screen"
        static let exitTitle = "Exit Full Screen"
    }

    struct Focus: Codable, Equatable {
        let process: Int32
        let front: Front
        let items: Items
        let screen: Screen
        let fullScreen: Bool
        let screenCommand: ScreenCommand
        let fullScreenBounds: CGRect?
        let menuBarVisible: Bool
        let trashPrompts: Int
        let trashCalls: Int
    }

    static let requirements = [
        "GITHUB_ACTIONS": "true",
        "GITHUB_REPOSITORY": "nervouna/real-coffee",
        "GITHUB_JOB": "vault-menu",
        "GITHUB_HEAD_REF": "638-mac-vault-menu",
        "RUNNER_ENVIRONMENT": "github-hosted",
        "RUNNER_OS": "macOS",
        "RC_VAULT_MENU_INPUT": "enabled",
    ]

    let root: URL
    var title: String { root.lastPathComponent }
    private var receipt: URL { root.appending(path: "focus.json") }

    init?(environment: [String: String], executable: URL) {
        guard Self.requirements.allSatisfy({ environment[$0.key] == $0.value }),
              let temp = environment["RUNNER_TEMP"], !temp.isEmpty,
              let path = environment["RC_VAULT_MENU_DIRECTORY"],
              path.hasPrefix(temp + "/rc-vault-menu.")
        else { return nil }
        root = URL(filePath: path, directoryHint: .isDirectory).resolvingSymlinksInPath()
        let parent = URL(filePath: temp, directoryHint: .isDirectory).resolvingSymlinksInPath()
        guard root.deletingLastPathComponent().path == parent.path,
              executable.resolvingSymlinksInPath().path.hasPrefix(root.path + "/DerivedData/"),
              FileManager.default.fileExists(atPath: root.appending(path: "allowed").path)
        else { return nil }
    }

    func store(_ focus: Focus) {
        do {
            try JSONEncoder().encode(focus).write(to: receipt, options: .atomic)
        } catch {
            exit(EXIT_FAILURE)
        }
    }

    func focus() throws -> Focus {
        try JSONDecoder().decode(Focus.self, from: Data(contentsOf: receipt))
    }

    func mark(_ stage: String) {
        do {
            try Data().write(to: root.appending(path: stage), options: .atomic)
        } catch {
            exit(EXIT_FAILURE)
        }
    }

    func reached(_ stage: String) -> Bool {
        FileManager.default.fileExists(atPath: root.appending(path: stage).path)
    }
}
