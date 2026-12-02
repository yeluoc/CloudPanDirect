import SwiftUI

/// v90：方案卡 —— 首页最上面那张卡。方案名、免流身份、网关数、首选网关都在这一张里，
/// 取代原来的三条 Toggle 平铺；切换方案用上面的分段控件（同一个 `profile.kind`，行为不变）。
/// v92：按预览稿把状态挪到右上角（隧道已生效 / 未启动），标题左侧不再堆圆点。
struct SchemeCard: View {
    let kind: ProxyProfileKind
    let policy: GatewayPolicy?
    let isActive: Bool
    let isBusy: Bool
    let preferredGateway: String?
    let palette: AppPalette

    private var identity: String {
        guard let policy else { return "未启用免流网关" }
        return policy.identityText
    }

    private var gatewayCount: Int { policy?.servers.count ?? 0 }

    private var primaryGateway: String {
        if let preferredGateway, !preferredGateway.isEmpty { return preferredGateway }
        return policy?.servers.first?.host ?? "—"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(kind == .pan ? "云盘直连" : (kind == .fraud ? "反诈直连" : "百度直连"))
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(palette.onSchemeText)
                Spacer(minLength: 6)
                if isBusy {
                    ProgressView().scaleEffect(0.7)
                } else {
                    Text(isActive ? "隧道已生效" : "未启动")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(isActive ? palette.accent : palette.onSchemeSub)
                }
            }

            Text("免流身份 \(identity)")
                .font(.system(size: 13, design: .monospaced))
                .foregroundStyle(palette.onSchemeSub)
                .lineLimit(2)
                .minimumScaleFactor(0.72)

            HStack(spacing: 6) {
                chip("\(gatewayCount) 个网关")
                chip("首选 \(primaryGateway)")
                chip(kind.configFileName)
            }
        }
        .padding(15)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(
                    LinearGradient(colors: palette.schemeGradient,
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(palette.stroke, lineWidth: 1)
        )
    }

    private func chip(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(palette.onSchemeSub)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Capsule().fill(palette.onSchemeSub.opacity(0.12)))
            .lineLimit(1)
    }
}

/// v92：流量三栏 —— 实时网速 / 免流 / 计费。
///
/// 按用户要求去掉了「合计」与环形占比：只留三个数，中间一条细分隔线。
/// 数值口径没变：网速 = 网关速率 + 直连速率；免流 = 走网关的字节；计费 = 没走网关的字节。
struct TrafficTripleCard: View {
    let gatewayRate: Double
    let directRate: Double
    let gatewayBytes: Int
    let directBytes: Int
    let palette: AppPalette

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            cell("实时网速", TrafficFormat.rate(gatewayRate + directRate), palette.accent)
            divider
            cell("免流", TrafficFormat.bytes(gatewayBytes), palette.text)
            divider
            cell("计费", TrafficFormat.bytes(directBytes), palette.warn)
        }
        .padding(.vertical, 13)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous).fill(palette.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(palette.stroke, lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
    }

    private func cell(_ title: String, _ value: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.system(size: 10.5))
                .foregroundStyle(palette.subText)
            Text(value)
                .font(.system(size: 19, weight: .bold, design: .rounded))
                .foregroundStyle(color)
                .lineLimit(1)
                .minimumScaleFactor(0.62)
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var divider: some View {
        Rectangle()
            .fill(palette.stroke)
            .frame(width: 1)
            .padding(.vertical, 2)
    }
}

/// v92：首页分组卡 —— 一组入口行，行间一条细线，整组一张圆角卡。
struct HomeGroup<Content: View>: View {
    let palette: AppPalette
    let content: Content

    init(palette: AppPalette, @ViewBuilder content: () -> Content) {
        self.palette = palette
        self.content = content()
    }

    var body: some View {
        VStack(spacing: 0) {
            content
        }
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(palette.card))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(palette.stroke, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
}

/// 分组卡里的行分割线：从文字左边缘起画，不顶到卡边。
struct HomeRowDivider: View {
    let palette: AppPalette

    var body: some View {
        Rectangle()
            .fill(palette.stroke)
            .frame(height: 1)
            .padding(.leading, 52)
    }
}

/// v92：首页入口行 —— 图标 + 标题/副标题 + 右侧箭头，点整行触发。
struct HomeRow: View {
    enum Chevron: Equatable {
        case right, up, down, none
    }

    let icon: String
    let title: String
    var subtitle: String? = nil
    var chevron: Chevron = .right
    let palette: AppPalette
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 11) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.accent)
                    .frame(width: 28, height: 28)
                    .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(palette.accentSoft))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(palette.text)
                    if let subtitle {
                        Text(subtitle)
                            .font(.system(size: 11.5))
                            .foregroundStyle(palette.subText)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 6)
                if chevron != .none {
                    Image(systemName: symbol)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.subText.opacity(0.6))
                }
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 11)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var symbol: String {
        switch chevron {
        case .right: return "chevron.right"
        case .up: return "chevron.up"
        case .down: return "chevron.down"
        case .none: return "chevron.right"
        }
    }
}

/// v92：关于区的概念示意 —— 三段渐变竖排，跟着深浅色走。
/// 用代码画而不是塞位图：不占工程体积，主题切换也不用换图。
struct AboutArtCard: View {
    let palette: AppPalette
    /// 由调用方传当前配色，别在视图里靠比色判断（Color 相等性不可靠）。
    let isDark: Bool

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                LinearGradient(
                    colors: isDark
                        ? [Color(red: 0.05, green: 0.10, blue: 0.16), Color(red: 0.03, green: 0.04, blue: 0.09)]
                        : [Color(red: 0.93, green: 0.97, blue: 1.0), Color(red: 0.88, green: 0.93, blue: 0.99)],
                    startPoint: .top, endPoint: .bottom
                )
                HStack(spacing: 5) {
                    panel(colors: [Color(red: 0.05, green: 0.55, blue: 0.62), Color(red: 0.02, green: 0.28, blue: 0.42)])
                    panel(colors: [Color(red: 0.06, green: 0.40, blue: 0.55), Color(red: 0.04, green: 0.20, blue: 0.36)])
                    panel(colors: [Color(red: 0.32, green: 0.12, blue: 0.55), Color(red: 0.22, green: 0.06, blue: 0.38)])
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 14)
            }
            .frame(height: 122)
            .clipped()

            HStack(spacing: 6) {
                Text("三种模式各自独立的网关与直连名单（概念示意）")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.subText)
                Spacer(minLength: 4)
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 10)
        }
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(palette.card))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(palette.stroke, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("概念示意图：三种模式各自独立的网关与直连名单")
    }

    private func panel(colors: [Color]) -> some View {
        RoundedRectangle(cornerRadius: 3, style: .continuous)
            .fill(
                LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .stroke(Color.white.opacity(isDark ? 0.10 : 0.35), lineWidth: 1)
            )
            .frame(maxWidth: .infinity)
    }
}

/// v91：卡片容器 —— 弹层里各个功能区的基本单元（自定义背景 + 圆角 + 细描边 + 可选标题）。
struct CardContainer<Content: View>: View {
    let palette: AppPalette
    var title: String? = nil
    let content: Content

    init(palette: AppPalette, title: String? = nil, @ViewBuilder content: () -> Content) {
        self.palette = palette
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title {
                Text(title)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(palette.subText)
                    .textCase(.uppercase)
                    .padding(.leading, 4)
            }
            VStack(alignment: .leading, spacing: 12) {
                content
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous).fill(palette.card)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(palette.stroke, lineWidth: 1)
            )
        }
    }
}

/// v91：弹层里的入口行 —— 图标 + 标题/副标题 + 右侧值 + 箭头，点整行触发。
struct EntryRow: View {
    let icon: String
    let title: String
    var subtitle: String? = nil
    var value: String? = nil
    var showsArrow: Bool = true
    let palette: AppPalette
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.accent)
                    .frame(width: 26, height: 26)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(palette.accentSoft))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.callout)
                        .foregroundStyle(palette.text)
                    if let subtitle {
                        Text(subtitle)
                            .font(.caption2)
                            .foregroundStyle(palette.subText)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 6)
                if let value {
                    Text(value)
                        .font(.caption)
                        .foregroundStyle(palette.subText)
                        .lineLimit(1)
                }
                if showsArrow {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(palette.subText.opacity(0.6))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}