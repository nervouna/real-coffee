import Foundation

public func vaultDateDisplayText(
    _ raw: String,
    locale: Locale = .current,
    timeZone: TimeZone = .current
) -> String {
    let withFraction = ISO8601DateFormatter()
    withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let withoutFraction = ISO8601DateFormatter()
    withoutFraction.formatOptions = [.withInternetDateTime]
    guard let date = withFraction.date(from: raw) ?? withoutFraction.date(from: raw) else {
        return raw
    }
    let formatter = DateFormatter()
    formatter.locale = locale
    formatter.timeZone = timeZone
    formatter.dateStyle = .medium
    formatter.timeStyle = .short
    return formatter.string(from: date)
}
