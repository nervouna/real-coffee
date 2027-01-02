import SwiftUI

struct iOSCardBrand {
    let name: String
    let image: UIImage?

    var brandRow: String? { image == nil ? name : nil }

    @MainActor
    init?(_ stored: String?, hasNumber: Bool, load: (String) -> UIImage? = { UIImage(named: $0) }) {
        guard let name = stored?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
            return nil
        }
        self.name = name
        image = hasNumber ? Self.asset(for: name).flatMap(load) : nil
    }

    private static func asset(for name: String) -> String? {
        switch name.lowercased() {
        case "visa": "card-visa"
        case "mastercard", "master card": "card-mastercard"
        case "amex", "american express", "americanexpress": "card-american-express"
        case "discover": "card-discover"
        case "diners club", "dinersclub": "card-diners-club"
        case "jcb": "card-jcb"
        case "maestro": "card-maestro"
        case "unionpay", "union pay": "card-unionpay"
        case "rupay": "card-rupay"
        default: nil
        }
    }
}

struct iOSCardMark: View {
    let name: String
    let image: UIImage
    @Environment(\.pixelLength) private var pixelLength

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: iOSLayout.cardMarkRadius)
        Image(uiImage: image)
            .renderingMode(.original)
            .resizable()
            .scaledToFit()
            .frame(width: iOSLayout.cardMarkSize.width, height: iOSLayout.cardMarkSize.height)
            .background(.white)
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(.black.opacity(0.18), lineWidth: pixelLength)
            }
            .accessibilityLabel(Text(name))
            .accessibilityIdentifier("card-network-mark")
    }
}
