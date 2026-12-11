import Foundation

private let utcCalendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar
}()

private func daysUntil(expiry: String, today: Date) -> Int? {
    let parts = expiry.split(separator: "-", omittingEmptySubsequences: false).compactMap { Int($0) }
    guard parts.count == 3,
          let expiryDate = utcCalendar.date(
              from: DateComponents(year: parts[0], month: parts[1], day: parts[2])
          )
    else {
        return nil
    }
    return utcCalendar.dateComponents(
        [.day],
        from: utcCalendar.startOfDay(for: today),
        to: expiryDate
    ).day
}

public func expiringCredentialRowText(expiry: String, today: Date = .now) -> String {
    guard let days = daysUntil(expiry: expiry, today: today) else {
        return expiry
    }
    switch days {
    case ..<0: return "Expired"
    case 0: return "Expires today"
    case 1: return "Expires in 1 day"
    default: return "Expires in \(days) days"
    }
}

public func expiringCredentialDueText(expiry: String, today: Date = .now) -> String? {
    guard let days = daysUntil(expiry: expiry, today: today), days <= 30 else {
        return nil
    }
    return expiringCredentialRowText(expiry: expiry, today: today)
}
