import AppKit
import Darwin

enum TrashStage: String, CaseIterable, Codable {
    case filtered, context, selectionPrompt, cancelled
    case itemMenu, itemPrompt, itemCancelled
    case vaultMenu, vaultPrompt, vaultCancelled
    case sidebarMenu, sidebarPrompt, sidebarCancelled
    case allPrompt, progress, stopping, finished, dismissed

    var sheet: Bool {
        switch self {
        case .selectionPrompt, .itemPrompt, .vaultPrompt, .sidebarPrompt, .allPrompt: true
        default: false
        }
    }

    var menu: Bool {
        switch self {
        case .context, .itemMenu, .vaultMenu, .sidebarMenu: true
        default: false
        }
    }

    var rowTitle: String? {
        switch self {
        case .filtered: "Visible b"
        case .vaultCancelled: "Trash"
        default: nil
        }
    }
}

struct TrashRequest: Codable, Equatable {
    let id: UUID
    let stage: TrashStage
}

struct TrashReceipt: Codable {
    let request: TrashRequest
    let pid: Int32
    let main: Int
    let key: Int
    let time: UInt64
    var selectedRow: CGRect?

    func matchesRow(_ frame: CGRect) -> Bool {
        guard let selectedRow, !selectedRow.isEmpty, !frame.isEmpty else { return false }
        return selectedRow.contains(CGPoint(x: frame.midX, y: frame.midY))
            && frame.contains(CGPoint(x: selectedRow.midX, y: selectedRow.midY))
    }

    func rowCenter(in window: CGRect, matching frames: [CGRect]) -> CGPoint? {
        guard let selectedRow, !selectedRow.isEmpty, !window.isEmpty, let first = frames.first,
              frames.allSatisfy({ $0 == first }), window.contains(first),
              matchesRow(first.offsetBy(dx: -window.minX, dy: -window.minY)) else { return nil }
        return CGPoint(x: window.minX + selectedRow.midX, y: window.minY + selectedRow.midY)
    }

    func matches(
        _ request: TrashRequest, pid: Int32, main: Int?, sheet: Int?,
        now: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) -> Bool {
        guard self.request == request, pid > 0, self.pid == pid, self.main > 0, key > 0,
              main == nil || main == self.main, request.stage.sheet == (self.main != key),
              now >= time, now - time < 500_000_000 else { return false }
        return sheet == nil || !request.stage.sheet || sheet == key
    }
}

struct TrashRun: Sendable {
    enum Role: String {
        case host = "TrashInputHost"
        case runner = "TrashInputUITests-Runner"
    }

    static let identifier = "io.damao.realcoffee.dev.trash-input"
    static let required = [
        "GITHUB_ACTIONS": "true", "GITHUB_EVENT_NAME": "pull_request",
        "GITHUB_REPOSITORY": "nervouna/real-coffee", "GITHUB_JOB": "trash-input",
        "GITHUB_HEAD_REF": "644-mac-trash", "GITHUB_BASE_REF": "main",
        "RUNNER_ENVIRONMENT": "github-hosted", "RUNNER_OS": "macOS", "RUNNER_ARCH": "ARM64",
        "RC_TRASH_INPUT": "enabled", "RC_TRASH_DESTINATION": "platform=macOS,arch=arm64",
    ]

    let environment: [String: String]
    let root: URL
    var title: String { root.lastPathComponent }
    var host: URL { bundle(.host) }

    init?(_ source: [String: String], role: Role, executable: URL) {
        let revisions = ["GITHUB_SHA", "RC_TRASH_TREE", "RC_TRASH_BASE", "RC_TRASH_HEAD"]
        let fields = Set(Array(Self.required.keys) + revisions + [
            "GITHUB_RUN_ID", "GITHUB_RUN_ATTEMPT", "RUNNER_TEMP", "RC_TRASH_ROOT",
        ])
        guard Self.required.allSatisfy({ source[$0.key] == $0.value }),
              revisions.allSatisfy({ source[$0]?.wholeMatch(of: /[a-f0-9]{40}/) != nil }),
              let id = source["GITHUB_RUN_ID"], id.wholeMatch(of: /[1-9][0-9]*/) != nil,
              let attempt = source["GITHUB_RUN_ATTEMPT"], attempt.wholeMatch(of: /[1-9][0-9]*/) != nil,
              let temp = source["RUNNER_TEMP"], temp.hasPrefix("/"),
              let path = source["RC_TRASH_ROOT"], path.hasPrefix("/") else { return nil }
        environment = source.filter { fields.contains($0.key) }
        root = URL(filePath: path, directoryHint: .isDirectory).resolvingSymlinksInPath()
        let parent = URL(filePath: temp, directoryHint: .isDirectory).resolvingSymlinksInPath()
        guard root.path == path, root.deletingLastPathComponent().path == parent.path,
              title.hasPrefix("rc-trash.\(id).\(attempt)."),
              title.wholeMatch(of: /rc-trash\.[0-9]+\.[0-9]+\.[a-zA-Z0-9]{8}/) != nil,
              matches(executable, role), authorized else { return nil }
    }

    private func bundle(_ role: Role) -> URL {
        root.appending(path: "DerivedData/Build/Products/Debug/\(role.rawValue).app", directoryHint: .isDirectory)
    }

    private func matches(_ executable: URL?, _ role: Role) -> Bool {
        let expected = bundle(role).appending(path: "Contents/MacOS/\(role.rawValue)")
        return executable?.resolvingSymlinksInPath().path == expected.path
    }

    var authorized: Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: root.path),
              attributes[.type] as? FileAttributeType == .typeDirectory,
              attributes[.ownerAccountID] as? UInt32 == getuid(),
              attributes[.posixPermissions] as? Int == 0o700,
              let permit: [String: String] = read("permit") else { return false }
        return permit == environment
    }

    @MainActor
    var hosts: [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: Self.identifier)
    }

    @MainActor
    func owns(_ host: NSRunningApplication) -> Bool {
        hosts.count == 1 && hosts.first == host && !host.isTerminated && matches(host.executableURL, .host)
    }

    @MainActor
    func activeHost(_ host: NSRunningApplication) -> Bool {
        owns(host) && host == NSWorkspace.shared.frontmostApplication && authorized
    }

    @MainActor
    func validRunner(_ pid: Int32) -> Bool {
        guard pid > 0, let runner = NSRunningApplication(processIdentifier: pid) else { return false }
        return !runner.isTerminated && matches(runner.executableURL, .runner)
    }

    func write<T: Encodable>(_ value: T, to name: String) throws {
        try JSONEncoder().encode(value).write(to: root.appending(path: name), options: .atomic)
    }

    func read<T: Decodable>(_ name: String) -> T? {
        let file = root.appending(path: name)
        guard file.resolvingSymlinksInPath().path == file.path, let bytes = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(T.self, from: bytes)
    }

    func mark(_ name: String) throws {
        try Data().write(to: root.appending(path: "checks/\(name)"), options: .withoutOverwriting)
    }
}
