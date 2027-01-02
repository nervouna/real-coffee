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
