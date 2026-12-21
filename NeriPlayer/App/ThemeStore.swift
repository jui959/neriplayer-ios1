import SwiftUI
import UIKit

/// 自訂主題色：預設色票 + ColorPicker 任意顏色。
/// 以 hex 字串存 UserDefaults，@Published 變更即時套用到全域 .tint，
/// 不需重開 App；ColorPicker 拖動時連續更新，同步即時預覽。
final class ThemeStore: ObservableObject {
    /// 目前預設色（與 Assets.xcassets/AccentColor 相同）。
    static let defaultHex = "F83755"
    private static let storageKey = "theme_accent_hex"

    struct Preset: Identifiable {
        let name: String
        let hex: String
        var id: String { hex }
        var color: Color { Color(hex: hex) }
    }

    static let presets: [Preset] = [
        Preset(name: "莓果紅", hex: "F83755"),
        Preset(name: "櫻花粉", hex: "FF7EB6"),
        Preset(name: "蜜桃橘", hex: "FF8A3D"),
        Preset(name: "檸檬黃", hex: "F5B301"),
        Preset(name: "薄荷綠", hex: "1DB954"),
        Preset(name: "湖水青", hex: "00B8A9"),
        Preset(name: "天空藍", hex: "2D9CDB"),
        Preset(name: "靛藍", hex: "3D5AFE"),
        Preset(name: "葡萄紫", hex: "8E44AD"),
        Preset(name: "可可棕", hex: "A9714B"),
    ]

    @Published private(set) var hex: String {
        didSet {
            UserDefaults.standard.set(hex, forKey: Self.storageKey)
        }
    }

    init() {
        let saved = UserDefaults.standard.string(forKey: Self.storageKey)
        hex = Color.normalizedHex(saved) ?? Self.defaultHex
    }

    var color: Color { Color(hex: hex) }

    func select(_ preset: Preset) {
        hex = preset.hex
    }

    func setColor(_ color: Color) {
        if let newHex = color.hexString, newHex != hex {
            hex = newHex
        }
    }

    func resetToDefault() {
        hex = Self.defaultHex
    }

    var isDefault: Bool { hex == Self.defaultHex }
}

extension Color {
    /// 由 "RRGGBB"（可帶 #）建立顏色；格式不合法時回退預設主題色。
    init(hex: String) {
        let normalized = Color.normalizedHex(hex) ?? ThemeStore.defaultHex
        var value: UInt64 = 0
        Scanner(string: normalized).scanHexInt64(&value)
        self.init(
            .sRGB,
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255,
            opacity: 1
        )
    }

    static func normalizedHex(_ raw: String?) -> String? {
        guard var s = raw?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
              !s.isEmpty else { return nil }
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, s.allSatisfy({ $0.isHexDigit }) else { return nil }
        return s
    }

    /// 轉回 "RRGGBB"；取不到 RGB 成分時回傳 nil。
    var hexString: String? {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard UIColor(self).getRed(&r, green: &g, blue: &b, alpha: &a) else { return nil }
        let clamp = { (v: CGFloat) in Int((min(max(v, 0), 1) * 255).rounded()) }
        return String(format: "%02X%02X%02X", clamp(r), clamp(g), clamp(b))
    }
}
