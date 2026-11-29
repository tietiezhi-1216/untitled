import Foundation
import SwiftUI

package struct PluginIcon: Codable, Equatable, Sendable {
    package var symbol: String
    package var tint: String

    package init(symbol: String, tint: String) {
        self.symbol = symbol
        self.tint = tint
    }

    package func validate() throws {
        guard symbol.range(of: #"^[a-zA-Z0-9.]{1,80}$"#, options: .regularExpression) != nil,
              tint.range(of: #"^#[0-9A-Fa-f]{6}$"#, options: .regularExpression) != nil else {
            throw PluginError.invalid("插件图标需要有效的 SF Symbol 和 #RRGGBB 颜色。")
        }
    }

    package var color: Color {
        let rgb = UInt32(tint.dropFirst(), radix: 16) ?? 0x5875E7
        return Color(red: Double((rgb >> 16) & 255) / 255, green: Double((rgb >> 8) & 255) / 255,
                     blue: Double(rgb & 255) / 255)
    }
}
