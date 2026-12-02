import SwiftUI

/// v90：外观模式（跟随系统 / 浅色 / 深色）。
///
/// 存在 `UserDefaults.standard`：只有 App 自己渲染界面，扩展（隧道进程）没有 UI，不需要跟随。
/// 值变化时通过 `@AppStorage` 观察，`.preferredColorScheme` 立即生效，不用重启 App。
enum AppearanceMode: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    /// 顶部切换按钮上的图标。
    var iconName: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max"
        case .dark: return "moon"
        }
    }

    /// 交给 `.preferredColorScheme`：nil 表示跟随系统。
    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

enum AppearancePreference {
    static let key = "appearance.mode"

    static var current: AppearanceMode {
        get {
            guard let raw = UserDefaults.standard.string(forKey: key),
                  let mode = AppearanceMode(rawValue: raw) else { return .system }
            return mode
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }
}

/// v90：深浅两套配色。所有自定义颜色都从这里取，避免视图里散落 `Color(white:)` 之类写死的值。
struct AppPalette {
    let background: Color
    let card: Color
    let stroke: Color
    let text: Color
    let subText: Color
    let accent: Color
    let accentSoft: Color
    let warn: Color
    /// 方案卡的渐变三段（浅色是淡青蓝，深色是深蓝紫）。
    let schemeGradient: [Color]
    /// 方案卡上的文字（渐变底上的对比色）。
    let onSchemeText: Color
    let onSchemeSub: Color

    static func resolve(_ scheme: ColorScheme) -> AppPalette {
        switch scheme {
        case .dark:
            return AppPalette(
                background: Color(red: 0.043, green: 0.055, blue: 0.086),
                card: Color(red: 0.086, green: 0.098, blue: 0.137),
                stroke: Color.white.opacity(0.10),
                text: Color.white.opacity(0.94),
                subText: Color.white.opacity(0.52),
                accent: Color(red: 0.20, green: 0.90, blue: 0.61),
                accentSoft: Color(red: 0.20, green: 0.90, blue: 0.61).opacity(0.16),
                warn: Color(red: 1.0, green: 0.76, blue: 0.42),
                schemeGradient: [
                    Color(red: 0.13, green: 0.19, blue: 0.40),
                    Color(red: 0.07, green: 0.10, blue: 0.22),
                    Color(red: 0.04, green: 0.06, blue: 0.12)
                ],
                onSchemeText: .white,
                onSchemeSub: Color.white.opacity(0.62)
            )
        default:
            return AppPalette(
                background: Color(red: 0.937, green: 0.949, blue: 0.969),
                card: .white,
                stroke: Color.black.opacity(0.06),
                text: Color(red: 0.07, green: 0.08, blue: 0.11),
                subText: Color(red: 0.42, green: 0.45, blue: 0.51),
                accent: Color(red: 0.05, green: 0.65, blue: 0.46),
                accentSoft: Color(red: 0.05, green: 0.65, blue: 0.46).opacity(0.12),
                warn: Color(red: 0.90, green: 0.52, blue: 0.06),
                schemeGradient: [
                    Color(red: 0.72, green: 0.86, blue: 0.97),
                    Color(red: 0.84, green: 0.91, blue: 0.98),
                    Color(red: 0.95, green: 0.96, blue: 0.99)
                ],
                onSchemeText: Color(red: 0.08, green: 0.12, blue: 0.24),
                onSchemeSub: Color(red: 0.24, green: 0.31, blue: 0.42)
            )
        }
    }
}