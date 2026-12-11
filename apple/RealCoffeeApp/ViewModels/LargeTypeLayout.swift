enum LargeTypeCharacterKind: Equatable {
    case letter
    case digit
    case symbol
    case whitespace
}

struct LargeTypeCell: Equatable {
    let character: Character
    let kind: LargeTypeCharacterKind
    let position: Int
}

struct LargeTypeLayout: Equatable {
    let rows: [[LargeTypeCell]]

    init(value: String, maximumRowLength: Int) {
        let rowLength = max(1, maximumRowLength)
        let cells = value.enumerated().map { offset, character in
            LargeTypeCell(
                character: character,
                kind: Self.kind(of: character),
                position: offset + 1
            )
        }
        rows = stride(from: 0, to: cells.count, by: rowLength).map {
            Array(cells[$0..<min($0 + rowLength, cells.count)])
        }
    }

    private static func kind(of character: Character) -> LargeTypeCharacterKind {
        if character.isWhitespace { return .whitespace }
        if character.isLetter { return .letter }
        if character.unicodeScalars.first?.properties.generalCategory == .decimalNumber {
            return .digit
        }
        return .symbol
    }
}
