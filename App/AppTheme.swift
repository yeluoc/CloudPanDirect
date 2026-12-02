import SwiftUI

/// v92：外观模式 —— 只有深色 / 浅色两态，默认深色。
///
/// 存 `UserDefaults.standard`：只有 App 自己渲染界面，扩展（隧道进程）没有 UI，不需要跟随系统。
/// 值变化时通过 `@AppStorage` 观察，`.preferredColorScheme` 立即生效，不用重启 App。
enum AppearanceMode: String, CaseIterable, Identifiable {
    case dark
    case light

    var id: String { rawValue }

    var title: String {
        switch self {
        case .dark: return "深色"
        case .light: return "浅色"
        }
    }

    /// 顶部切换按钮上的图标（显示的是「当前」外观）。
    var iconName: String {
        switch self {
        case .dark: return "moon"
        case .light: return "sun.max"
        }
    }

    /// 点一下换另一种。
    var toggled: AppearanceMode {
        self == .dark ? .light : .dark
    }

    var colorScheme: ColorScheme {
        self == .dark ? .dark : .light
    }
}

enum AppearancePreference {
    static let key = "appearance.mode"

    /// v92：把 v90 的 `system` 旧值迁移成 `dark`，只在启动时调一次。
    static func migrateLegacyValue() {
        guard let raw = UserDefaults.standard.string(forKey: key), raw == "system" else { return }
        UserDefaults.standard.set(AppearanceMode.dark.rawValue, forKey: key)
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