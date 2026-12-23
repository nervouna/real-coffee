import RealCoffeeKit
import SwiftUI

struct VaultRowLabel<SubtitleStyle: ShapeStyle>: View {
    let item: FfiVaultItem
    let subtitle: String?
    let subtitleStyle: SubtitleStyle
    var favoriteColor: Color = .yellow
    var titleSpacing: CGFloat = 4

    private var lineSpacing: CGFloat { 2 }

    var body: some View {
        if let subtitle {
            VStack(alignment: .leading, spacing: lineSpacing) {
                title
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(subtitleStyle)
                    .lineLimit(1)
            }
        } else {
            ZStack(alignment: .leading) {
                VStack(spacing: lineSpacing) {
                    Text(" ").fontWeight(.medium)
                    Text(" ").font(.caption)
                }
                .hidden()
                title
            }
        }
    }

    private var title: some View {
        HStack(spacing: titleSpacing) {
            Text(item.name)
                .fontWeight(.medium)
                .lineLimit(1)
            if item.favorite {
                Image(systemName: "star.fill")
                    .font(.caption2)
                    .foregroundStyle(favoriteColor)
            }
        }
    }
}
