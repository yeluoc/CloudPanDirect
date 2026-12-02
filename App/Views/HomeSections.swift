import SwiftUI

/// v96：方案卡 —— 只剩两行：第一行左边当前 IP（与下面「免流」左对齐）、右上角运行状态与外观按钮；
/// 第二行是三栏指标。标题「云盘直连」与状态圆点在用户要求下删掉，避免和顶部标题重复。
struct SchemeCard: View {
    let ipText: String
    let isActive: Bool
    let appearanceIcon: String
    let gatewayBytes: Int
    let directBytes: Int
    let slotUsed: Int
    let slotLimit: Int
    let slotOverflow: Int
    let palette: AppPalette
    let onToggleAppearance: () -> Void

    private var slotValue: String {
        slotLimit > 0 ? "\(slotUsed)/\(slotLimit)" : "—"
    }

    private var slotColor: Color {
        if slotOverflow > 0 { return palette.warn }
        if slotLimit > 0, slotUsed >= slotLimit { return palette.warn }
        return palette.onSchemeText
    }

    private var slotFootnote: String {
        if slotOverflow > 0 { return "超发 \(slotOverflow) 次" }
        if slotLimit > 0, slotUsed >= slotLimit { return "已打满" }
        return ""
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                // 与三栏里的文字保持同样的 12pt 内边距，「IP」才会和「免流」对齐。
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("IP")
                        .font(.system(size: 10.5))
                        .foregroundStyle(palette.onSchemeSub)
                    Text(ipText)
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .foregroundStyle(palette.accent)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .textSelection(.enabled)
                }
                .padding(.horizontal, 12)

                Spacer(minLength: 6)

                HStack(spacing: 8) {
                    Text(isActive ? "运行中" : "待机")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(isActive ? palette.accent : palette.onSchemeSub)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(isActive ? palette.accentSoft : palette.onSchemeSub.opacity(0.12)))
                    Button(action: onToggleAppearance) {
                        Image(systemName: appearanceIcon)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(palette.onSchemeSub)
                            .frame(width: 26, height: 26)
                            .background(Circle().fill(palette.onSchemeSub.opacity(0.14)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("切换深浅色")
                }
            }

            // v97：按用户要求去掉三栏之间的竖线，「超发 N 次」直接跟在数值后面同行显示。
            HStack(alignment: .top, spacing: 8) {
                metric("免流", TrafficFormat.bytes(gatewayBytes), palette.accent, "")
                metric("计费", TrafficFormat.bytes(directBytes), palette.warn, "")
                metric("网关并发", slotValue, slotColor, slotFootnote, hugContent: true)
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

    private func metric(_ title: String, _ value: String, _ color: Color, _ footnote: String,
                        hugContent: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 10.5))
                .foregroundStyle(palette.onSchemeSub)
            // 固定行高：有没有「超发 N 次」都不改变卡片高度，三栏也一直对齐。
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(value)
                    .font(.system(size: 18, weight: .bold, design: .rounded))
                    .foregroundStyle(color)
                    .lineLimit(1)
                    .minimumScaleFactor(0.62)
                if !footnote.isEmpty {
                    Text(footnote)
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(palette.warn)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .frame(height: 22, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: hugContent ? nil : .infinity, alignment: .leading)
        .fixedSize(horizontal: hugContent, vertical: false)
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
    /// 图标与文字之间。
    static let gap: CGFloat = 11
    /// 行上下内边距。
    static let vertical: CGFloat = 11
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
            .padding(.vertical, HomeRowMetrics.vertical)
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