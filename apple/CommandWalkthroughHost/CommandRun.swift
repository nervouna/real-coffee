import AppKit
import Darwin
import Foundation

enum CommandStep: String, CaseIterable, Codable {
    case ready, contextualNote, cancelled, newFolder, folderNamed, folderCreated
    case folderLogin, nameFocused, draftNamed, saved, renameFolder, renameSelected, renameTyped
    case renamed, duplicate, duplicateCancelled, trashConfirmation, trashCancelled, confirmedTarget
    case trashed, trashOpened, trashSelected, backToFolder, trashReopened, trashReselected, restored, detailsHidden
    case quickSearch, quickResult, handoff, itemCopied, revealed, masked
    case passwordPage, usernamePage, pageCopied, dismissed
    case findFocused, filtered, selectAll, textProtected, cleared, locked

    var rowTitle: String? {
        switch self {
        case .trashed, .backToFolder: "Trash"
        case .trashOpened, .trashReopened: "w"
        default: nil
        }
    }

    var usesMainWindow: Bool {
        switch self {
        case .contextualNote, .newFolder, .folderNamed, .folderLogin, .nameFocused, .draftNamed,
             .renameFolder, .renameSelected, .renameTyped, .duplicate, .trashConfirmation, .confirmedTarget,
             .quickSearch, .quickResult, .passwordPage, .usernamePage, .pageCopied: false
        default: true
        }
    }
}

struct CommandRequest: Codable, Equatable {
    let id: UUID
    let step: CommandStep
    let menu: String?

    init(step: CommandStep, menu: String? = nil) {
        id = UUID()
        self.step = step
        self.menu = menu
    }
}

struct CommandReceipt: Codable {
    let request: CommandRequest
    let process: Int32
    let main: Int
    let key: Int?
    let time: UInt64
    var rowFrame: CGRect?

    func matchesRow(_ candidate: CGRect) -> Bool {
        guard let rowFrame, !rowFrame.isEmpty, !candidate.isEmpty else { return false }
        return rowFrame.contains(CGPoint(x: candidate.midX, y: candidate.midY))
            && candidate.contains(CGPoint(x: rowFrame.midX, y: rowFrame.midY))
    }

    func isFresh(at now: UInt64) -> Bool {
        now >= time && now - time < 500_000_000
    }

    func accepts(
        _ expected: CommandRequest, process: Int32, main: Int?, panel: Int? = nil,
        now: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) -> Bool {
        guard request == expected, self.process == process, process > 0, self.main > 0, let key, key > 0,
              main == nil || main == self.main, (self.main == key) == expected.step.usesMainWindow,
              isFresh(at: now) else { return false }
        if !expected.step.usesMainWindow, let panel { return key == panel }
        return true
    }
}

struct CommandRun: Sendable {
    enum Role: String {
        case host = "CommandWalkthroughHost"
        case runner = "CommandWalkthroughUITests-Runner"
    }

    static let identifier = "io.damao.realcoffee.dev.command-walkthrough"
    static let requirements = [
        "GITHUB_ACTIONS": "true", "GITHUB_EVENT_NAME": "pull_request",
        "GITHUB_REPOSITORY": "nervouna/real-coffee", "GITHUB_JOB": "command-walkthrough",
        "GITHUB_HEAD_REF": "751-mac-command-walkthrough", "GITHUB_BASE_REF": "main",
        "RUNNER_ENVIRONMENT": "github-hosted", "RUNNER_OS": "macOS", "RUNNER_ARCH": "ARM64",
        "RC_COMMAND_INPUT": "enabled", "RC_COMMAND_DESTINATION": "platform=macOS,arch=arm64",
    ]

    let environment: [String: String]
    let root: URL
    var title: String { root.lastPathComponent }
    var host: URL { bundle(.host) }

    init?(_ source: [String: String], executable: URL, role: Role) {
        let identifiers = ["GITHUB_RUN_ID", "GITHUB_RUN_ATTEMPT"]
        let revisions = ["GITHUB_SHA", "RC_COMMAND_TREE", "RC_COMMAND_BASE", "RC_COMMAND_HEAD"]
        let paths = ["RUNNER_TEMP", "RC_COMMAND_ROOT"]
        let fields = Set(Array(Self.requirements.keys) + identifiers + revisions + paths)
        guard Self.requirements.allSatisfy({ source[$0.key] == $0.value }),
              identifiers.allSatisfy({ source[$0]?.wholeMatch(of: /[1-9][0-9]*/) != nil }),
              revisions.allSatisfy({ source[$0]?.wholeMatch(of: /[a-f0-9]{40}/) != nil }),
              let temp = source["RUNNER_TEMP"], temp.hasPrefix("/"),
              let path = source["RC_COMMAND_ROOT"],
              let id = source["GITHUB_RUN_ID"], let attempt = source["GITHUB_RUN_ATTEMPT"]
        else { return nil }
        environment = source.filter { fields.contains($0.key) }
        let parent = URL(filePath: temp, directoryHint: .isDirectory).resolvingSymlinksInPath()
        root = URL(filePath: path, directoryHint: .isDirectory).resolvingSymlinksInPath()
        guard path == root.path, root.deletingLastPathComponent().path == parent.path,
              title.hasPrefix("rc-commands.\(id).\(attempt)."),
              title.wholeMatch(of: /rc-commands\.[0-9]+\.[0-9]+\.[A-Za-z0-9]{8}/) != nil,
              matches(executable, role: role), isArmed else { return nil }
    }

    private func bundle(_ role: Role) -> URL {
        root.appending(path: "DerivedData/Build/Products/Debug/\(role.rawValue).app", directoryHint: .isDirectory)
    }

    private func matches(_ url: URL?, role: Role) -> Bool {
        let expected = bundle(role).appending(path: "Contents/MacOS/\(role.rawValue)")
        return url?.resolvingSymlinksInPath().path == expected.path
    }

    var isArmed: Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: root.path),
              attributes[.type] as? FileAttributeType == .typeDirectory,
              attributes[.ownerAccountID] as? UInt32 == getuid(),
              attributes[.posixPermissions] as? Int == 0o700,
              let permit: [String: String] = read("permit")
        else { return false }
        return permit == environment
    }

    @MainActor
    var hosts: [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: Self.identifier)
    }

    @MainActor
    func isFixture(_ application: NSRunningApplication) -> Bool {
        application.bundleIdentifier == Self.identifier && !application.isTerminated
            && matches(application.executableURL, role: .host)
    }

    @MainActor
    func acceptsCaller(_ process: Int32, role: Role) -> Bool {
        guard process > 0, let application = NSRunningApplication(processIdentifier: process),
              !application.isTerminated else { return false }
        return matches(application.executableURL, role: role)
    }

    func write<T: Encodable>(_ value: T, to name: String) throws {
        try JSONEncoder().encode(value).write(to: root.appending(path: name), options: .atomic)
    }

    func read<T: Decodable>(_ name: String) -> T? {
        let url = root.appending(path: name)
        guard url.resolvingSymlinksInPath().path == url.path,
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    func record(_ stage: String) throws {
        try Data().write(to: root.appending(path: "checks/\(stage)"), options: .withoutOverwriting)
    }
}
