import Foundation

public func vaultDateInstant(_ raw: String) -> Date? {
    let withFraction = ISO8601DateFormatter()
    withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let withoutFraction = ISO8601DateFormatter()
    withoutFraction.formatOptions = [.withInternetDateTime]
    return withFraction.date(from: raw) ?? withoutFraction.date(from: raw)
}

public func vaultDateDisplayText(
    _ raw: String,
    locale: Locale = .current,
    timeZone: TimeZone = .current
) -> String {
    guard let date = vaultDateInstant(raw) else {
        return raw
    }
    let formatter = DateFormatter()
    formatter.locale = locale
    formatter.timeZone = timeZone
    formatter.dateStyle = .medium
    formatter.timeStyle = .short
    return formatter.string(from: date)
}
