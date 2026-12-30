import Foundation

struct iOSDetailRowMenu: Equatable {
    enum Kind: Equatable {
        case field
        case link
        case variable
    }

    enum Action: Equatable {
        case open
        case copy
        case copyValue
        case copyAssignment
        case reveal
        case hide
        case showInLargeType

        var title: String {
            switch self {
            case .open: "Open"
            case .copy: "Copy"
            case .copyValue: "Copy Value"
            case .copyAssignment: "Copy KEY=VALUE"
            case .reveal: "Reveal"
            case .hide: "Hide"
            case .showInLargeType: "Show in Large Type"
            }
        }

        var systemImage: String {
            switch self {
            case .open: "arrow.up.right.square"
            case .copy, .copyValue: "doc.on.doc"
            case .copyAssignment: "equal.square"
            case .reveal: "eye"
            case .hide: "eye.slash"
            case .showInLargeType: "textformat.size"
            }
        }
    }

    let kind: Kind
    let value: String
    let isSecret: Bool
    let isRevealed: Bool
    let offersLargeType: Bool

    init(
        kind: Kind = .field,
        value: String,
        isSecret: Bool = false,
        isRevealed: Bool = false,
        offersLargeType: Bool = false
    ) {
        self.kind = kind
        self.value = value
        self.isSecret = isSecret
        self.isRevealed = isRevealed
        self.offersLargeType = offersLargeType
    }

    init(variableIsRevealed: Bool) {
        self.init(kind: .variable, value: "", isSecret: true, isRevealed: variableIsRevealed)
    }

    var openURL: URL? {
        guard kind == .link,
              let url = URL(string: value),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else {
            return nil
        }
        return url
    }

    var revealToggle: Action? {
        guard isSecret, kind == .variable || !value.isEmpty else {
            return nil
        }
        return isRevealed ? .hide : .reveal
    }

    var tapAction: Action? {
        if kind == .variable { return .copyValue }
        guard !value.isEmpty else {
            return nil
        }
        return openURL != nil ? .open : .copy
    }

    func action(_ action: Action) -> Action? {
        actions.contains(action) ? action : nil
    }

    var actions: [Action] {
        if kind == .variable {
            return [.copyValue, .copyAssignment, isRevealed ? .hide : .reveal]
        }
        guard !value.isEmpty else {
            return []
        }
        var result: [Action] = []
        if openURL != nil {
            result.append(.open)
        }
        result.append(.copy)
        if let toggle = revealToggle {
            result.append(toggle)
        }
        if offersLargeType {
            result.append(.showInLargeType)
        }
        return result
    }
}
