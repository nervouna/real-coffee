import Foundation

public enum CardNumberGrouping {
    public static func grouped(_ number: String) -> String {
        guard !number.isEmpty, number.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            return number
        }
        let sizes = number.count == 15 ? [4, 6, 5] : []
        var groups: [String] = []
        var rest = Substring(number)
        for size in sizes + Array(repeating: 4, count: number.count) where !rest.isEmpty {
            groups.append(String(rest.prefix(size)))
            rest = rest.dropFirst(size)
        }
        return groups.joined(separator: " ")
    }
}
