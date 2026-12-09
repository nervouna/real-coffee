import Foundation

private nonisolated(unsafe) let fractionalInstantFormatter: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter
}()

private nonisolated(unsafe) let wholeSecondInstantFormatter: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    return formatter
}()

public func vaultDateInstant(_ raw: String) -> Date? {
    fractionalInstantFormatter.date(from: raw) ?? wholeSecondInstantFormatter.date(from: raw)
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
