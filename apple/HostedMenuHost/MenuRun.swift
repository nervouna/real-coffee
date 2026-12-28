import Darwin
import Foundation

struct MenuRun {
    static let requirements = [
        "GITHUB_ACTIONS": "true",
        "GITHUB_REPOSITORY": "nervouna/real-coffee",
        "GITHUB_JOB": "hosted-menu",
        "RUNNER_ENVIRONMENT": "github-hosted",
        "RUNNER_OS": "macOS",
        "RC_MENU_INPUT": "enabled",
    ]
    static let password = "Synthetic95!Case"

    let root: URL
    var title: String { root.lastPathComponent }
    var pasteboardName: String { "io.damao.realcoffee.dev.menu.\(title)" }
    private var receiptURL: URL { root.appending(path: "delivery.json") }

    init?(environment: [String: String], executable: URL) {
        guard Self.requirements.allSatisfy({ environment[$0.key] == $0.value }),
              let path = environment["RC_MENU_DIRECTORY"],
              let temp = environment["RUNNER_TEMP"],
              !temp.isEmpty,
              path.hasPrefix(temp + "/rc-menu.")
        else {
            return nil
        }
        root = URL(filePath: path, directoryHint: .isDirectory).resolvingSymlinksInPath()
        let parent = URL(filePath: temp, directoryHint: .isDirectory).resolvingSymlinksInPath()
        guard root.deletingLastPathComponent().path == parent.path,
              executable.resolvingSymlinksInPath().path.hasPrefix(root.path + "/DerivedData/"),
              FileManager.default.fileExists(atPath: root.appending(path: "events").path)
        else {
            return nil
        }
    }

    func menuIdentifier(for click: Int) -> String {
        "\(title)-popup-\(click)"
    }

    func exposureRequest(for click: Int) -> URL {
        root.appending(path: "expose-\(click)")
    }

    func report(_ message: String) throws {
        let descriptor = Darwin.open(root.appending(path: "events").path, O_WRONLY | O_APPEND)
        guard descriptor >= 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try handle.write(contentsOf: Data((message + "\n").utf8))
        try handle.close()
    }

    func receipt() throws -> MenuReceipt {
        try JSONDecoder().decode(MenuReceipt.self, from: Data(contentsOf: receiptURL))
    }

    func record(_ receipt: MenuReceipt) {
        do {
            try JSONEncoder().encode(receipt).write(to: receiptURL, options: .atomic)
        } catch {
            exit(EXIT_FAILURE)
        }
    }
}

struct MenuReceipt: Codable {
    var focused = false
    var count = 0
    var receivedAt: UInt64 = 0
    var point = CGPoint.zero
    var kind = ""
    var primaryCount = 0
    var primaryAt: UInt64 = 0
    var primaryPoint = CGPoint.zero
    var passwordPresentedAt: UInt64 = 0
    var completed = 0
    var released = 0
    var menuStarts = 0
    var menuEnds = 0
    var trackingClick = 0
    var menuSampledAt: UInt64 = 0
    var menuStableSince: UInt64 = 0
    var menuPopulated = false
    var menuInWindow = false
    var endedAt: UInt64 = 0
}
