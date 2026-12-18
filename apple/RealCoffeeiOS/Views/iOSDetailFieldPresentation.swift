import Foundation

struct iOSDetailFieldPresentation {
    let value: String
    var format: (String) -> String = { $0 }

    var displayed: String {
        format(value)
    }

    var copied: String {
        value
    }
}

enum iOSCardBrandFallback {
    static func brandRow(brand: String?, number: String?) -> String? {
        guard let brand, !brand.isEmpty, number?.isEmpty ?? true else { return nil }
        return brand
    }
}
