extension GeneratorViewModel {
    func count(for group: CharacterClass) -> Int {
        guard let stored = storedCount(for: group) else { return 0 }
        return max(1, stored)
    }

    private func storedCount(for group: CharacterClass) -> Int? {
        switch group {
        case .uppercase: return includeUppercase ? minUppercase : nil
        case .lowercase: return includeLowercase ? minLowercase : nil
        case .digits: return includeDigits ? minDigits : nil
        case .symbols: return includeSymbols ? minSymbols : nil
        }
    }

    func countRange(for group: CharacterClass) -> ClosedRange<Int> {
        let others = totalCount - count(for: group)
        let lower = others == 0 && count(for: group) > 0 ? 1 : 0
        return lower...max(lower, length - others)
    }

    func setCount(_ value: Int, for group: CharacterClass) {
        guard countRange(for: group).contains(value) else { return }
        applyCount(value, for: group)
    }

    private func applyCount(_ value: Int, for group: CharacterClass) {
        let enabled = value > 0
        switch group {
        case .uppercase:
            minUppercase = value
            if includeUppercase != enabled { includeUppercase = enabled }
        case .lowercase:
            minLowercase = value
            if includeLowercase != enabled { includeLowercase = enabled }
        case .digits:
            minDigits = value
            if includeDigits != enabled { includeDigits = enabled }
        case .symbols:
            minSymbols = value
            if includeSymbols != enabled { includeSymbols = enabled }
        }
    }

    func prepareCounts() {
        let zeroCounts = CharacterClass.allCases.filter { storedCount(for: $0) == 0 }
        guard !zeroCounts.isEmpty else { return }
        fitCounts(to: length)
        for group in zeroCounts {
            applyCount(1, for: group)
        }
        regenerate()
    }

    func setPasswordLength(_ value: Int) {
        guard Self.lengthRange.contains(value) else { return }
        fitCounts(to: value)
        length = value
    }

    private var totalCount: Int {
        CharacterClass.allCases.reduce(0) { $0 + count(for: $1) }
    }

    private func fitCounts(to target: Int) {
        var excess = totalCount - target
        for group in CharacterClass.allCases.reversed() where excess > 0 {
            let current = count(for: group)
            guard current > 1 else { continue }
            let reduction = min(current - 1, excess)
            applyCount(current - reduction, for: group)
            excess -= reduction
        }
    }
}
