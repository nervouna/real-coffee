import Testing
@testable import RealCoffee

@Suite
struct LargeTypeLayoutTests {
    private static func cells(_ value: String, rowLength: Int = 100) -> [LargeTypeCell] {
        LargeTypeLayout(value: value, maximumRowLength: rowLength).rows.flatMap { $0 }
    }

    @Test
    func classifiesLettersDigitsWhitespaceAndSymbolsWithPositions() {
        let cells = Self.cells("aZ9 #")
        #expect(cells.map(\.kind) == [.letter, .letter, .digit, .whitespace, .symbol])
        #expect(cells.map(\.position) == [1, 2, 3, 4, 5])
        #expect(cells.map(\.character) == ["a", "Z", "9", " ", "#"])
    }

    @Test
    func graphemeClustersAreOneCell() {
        #expect(Self.cells("e\u{0301}").count == 1)
        #expect(Self.cells("👍🏽").count == 1)
        #expect(Self.cells("ж").count == 1)
    }

    @Test
    func nonAsciiLettersAreLetters() {
        #expect(Self.cells("ж").map(\.kind) == [.letter])
        #expect(Self.cells("é").map(\.kind) == [.letter])
        #expect(Self.cells("e\u{0301}").map(\.kind) == [.letter])
    }

    @Test
    func decimalDigitsOfAnyScriptAreDigits() {
        #expect(Self.cells("٣").map(\.kind) == [.digit])
    }

    @Test
    func emojiIsASymbol() {
        #expect(Self.cells("👍🏽").map(\.kind) == [.symbol])
    }

    @Test
    func tabAndNewlineAreWhitespace() {
        #expect(Self.cells("\t\n").map(\.kind) == [.whitespace, .whitespace])
    }

    @Test
    func rowsSplitAtMaximumLengthWithContinuingPositions() {
        let layout = LargeTypeLayout(value: String(repeating: "a", count: 25), maximumRowLength: 10)
        #expect(layout.rows.map(\.count) == [10, 10, 5])
        #expect(layout.rows[2].first?.position == 21)
        #expect(layout.rows.flatMap { $0 }.map(\.position) == Array(1...25))
    }

    @Test
    func exactMultipleHasNoTrailingEmptyRow() {
        let layout = LargeTypeLayout(value: String(repeating: "a", count: 20), maximumRowLength: 10)
        #expect(layout.rows.map(\.count) == [10, 10])
    }

    @Test
    func emptyValueHasNoRows() {
        #expect(LargeTypeLayout(value: "", maximumRowLength: 10).rows.isEmpty)
    }

    @Test
    func clusterCountsTowardRowLengthAsOne() {
        let layout = LargeTypeLayout(value: "👍🏽👍🏽👍🏽", maximumRowLength: 2)
        #expect(layout.rows.map(\.count) == [2, 1])
    }

    @Test
    func nonPositiveMaximumRowLengthMeansOneCellPerRow() {
        for length in [0, -5] {
            let layout = LargeTypeLayout(value: "abc", maximumRowLength: length)
            #expect(layout.rows.map(\.count) == [1, 1, 1])
            #expect(layout.rows.flatMap { $0 }.map(\.position) == [1, 2, 3])
        }
    }
}
