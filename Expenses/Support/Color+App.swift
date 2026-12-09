import SwiftUI
import UIKit

extension Color {
    static let appBackground = Color(uiColor: .systemGroupedBackground)
    static let cardBackground = Color(uiColor: .secondarySystemGroupedBackground)
    static let primaryText = Color.primary
    static let accentPurple = Color(uiColor: .systemBlue)
    static let highlightCyan = dynamic(light: "#087F5B", dark: "#53DBA2")
    static let taxReserve = dynamic(light: "#946000", dark: "#FFD071")
    static let danger = dynamic(light: "#B93650", dark: "#FF8294")
    static let destructiveSoftFill = dynamic(light: "#FAECEF", dark: "#351B22")

    private static func dynamic(
        light: String,
        dark: String
    ) -> Color {
        Color(
            uiColor: UIColor { trait in
                switch trait.userInterfaceStyle {
                case .dark:
                    return UIColor(hex: dark)
                default:
                    return UIColor(hex: light)
                }
            }
        )
    }
}

private extension UIColor {
    convenience init(hex: String) {
        let hex = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: hex).scanHexInt64(&int)

        let red = Double((int >> 16) & 0xFF) / 255
        let green = Double((int >> 8) & 0xFF) / 255
        let blue = Double(int & 0xFF) / 255

        self.init(red: red, green: green, blue: blue, alpha: 1)
    }
}
