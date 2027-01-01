import RealCoffeeKit
import SwiftUI

struct VaultRowLabel<SubtitleStyle: ShapeStyle>: View {
    let item: FfiVaultItem
    let subtitle: String?
    let subtitleStyle: SubtitleStyle
    var favoriteColor: Color = .yellow
    var titleSpacing: CGFloat = 4

    var body: some View {
        VaultRowLines(item: item, subtitle: subtitle, favoriteColor: favoriteColor, titleSpacing: titleSpacing) {
            Text($0).fontWeight(.medium).lineLimit(1)
        } caption: {
            Text($0).font(.caption).foregroundStyle(subtitleStyle).lineLimit(1)
        }
    }
}

struct VaultRowLines<Name: View, Caption: View>: View {
    let item: FfiVaultItem
    let subtitle: String?
    var favoriteColor: Color = .yellow
    var titleSpacing: CGFloat = 4
    let name: (String) -> Name
    let caption: (String) -> Caption

    private var lineSpacing: CGFloat { 2 }

    var body: some View {
        if let subtitle {
            VStack(alignment: .leading, spacing: lineSpacing) {
                title
                caption(subtitle)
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
            name(item.name)
            if item.favorite {
                Image(systemName: "star.fill")
                    .font(.caption2)
                    .foregroundStyle(favoriteColor)
            }
        }
    }
}
