import SwiftUI

/// v90：方案卡 —— 首页最上面那张卡。方案名、免流身份、网关数、首选网关都在这一张里，
/// 取代原来的三条 Toggle 平铺；切换方案用上面的分段控件（同一个 `profile.kind`，行为不变）。
/// v92：按预览稿把状态挪到右上角（隧道已生效 / 未启动），标题左侧不再堆圆点。
struct SchemeCard: View {
    let kind: ProxyProfileKind
    let policy: GatewayPolicy?
    let preferredGateway: String?
    /// v94：右上角显示当前出口 IP（原来这里是「隧道已生效 / 未启动」，挪到下面底部条）。
    let ipText: String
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
                VStack(alignment: .trailing, spacing: 2) {
                    Text("IP")
                        .font(.system(size: 10.5))
                        .foregroundStyle(palette.onSchemeSub)
                    Text(ipText)
                        .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(palette.accent)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .textSelection(.enabled)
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

/// v93：流量三栏 —— 免流 / 计费 / 网关并发。
///
/// 按用户要求换掉了「实时网速」：网速每天都是 0，看不看也没用；改成并发占用更有价值 ——
/// 打满或超发就标黄，第三栏下面再补一行「超发 N 次」，一眼能看出网关是不是在排队。
struct TrafficTripleCard: View {
    let gatewayBytes: Int
    let directBytes: Int
    let slotUsed: Int
    let slotLimit: Int
    let slotOverflow: Int
    let palette: AppPalette

    private var slotColor: Color {
        if slotOverflow > 0 { return palette.warn }
        if slotLimit > 0, slotUsed >= slotLimit { return palette.warn }
        return palette.text
    }

    private var slotValue: String {
        slotLimit > 0 ? "\(slotUsed)/\(slotLimit)" : "—"
    }

    private var slotFootnote: String? {
        if slotOverflow > 0 { return "超发 \(slotOverflow) 次" }
        if slotLimit > 0, slotUsed >= slotLimit { return "已打满" }
        return nil
    }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            cell("免流", TrafficFormat.bytes(gatewayBytes), palette.accent, nil)
            divider
            cell("计费", TrafficFormat.bytes(directBytes), palette.warn, nil)
            divider
            cell("网关并发", slotValue, slotColor, slotFootnote)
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

    private func cell(_ title: String, _ value: String, _ color: Color, _ footnote: String?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.system(size: 10.5))
                .foregroundStyle(palette.subText)
            Text(value)
                .font(.system(size: 19, weight: .bold, design: .rounded))
                .foregroundStyle(color)
                .lineLimit(1)
                .minimumScaleFactor(0.62)
            // v94：脚注行永远占位，超发时才显示文字，三列高度才不会跳。
            Text(footnote ?? " ")
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(palette.warn)
                .lineLimit(1)
                .opacity(footnote == nil ? 0 : 1)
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

/// v94：行内布局尺寸集中在这里，分割线缩进跟图标宽度联动，改 padding 不会再错位。
enum HomeRowMetrics {
    static let horizontal: CGFloat = 13
    static let icon: CGFloat = 28
    static let gap: CGFloat = 11
    /// 文字左边缘 = 左右内边距 + 图标 + 间距。
    static var textInset: CGFloat { horizontal + icon + gap }
}

/// 分组卡里的行分割线：从文字左边缘起画，不顶到卡边。
struct HomeRowDivider: View {
    let palette: AppPalette

    var body: some View {
        Rectangle()
            .fill(palette.stroke)
            .frame(height: 1)
            .padding(.leading, HomeRowMetrics.textInset)
    }
}

/// v92：首页入口行 —— 图标 + 标题/副标题 + 右侧箭头，点整行触发。
struct HomeRow: View {
    enum Chevron {
        case right, up, down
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
                    .frame(width: HomeRowMetrics.icon, height: HomeRowMetrics.icon)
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
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.subText.opacity(0.6))
            }
            .padding(.horizontal, HomeRowMetrics.horizontal)
            .padding(.vertical, HomeRowMetrics.gap)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var symbol: String {
        switch chevron {
        case .right: return "chevron.right"
        case .up: return "chevron.up"
        case .down: return "chevron.down"
        }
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