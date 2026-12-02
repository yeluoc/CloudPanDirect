import SwiftUI

/// v90：方案卡 —— 首页最上面那张卡。方案名、免流身份、网关数、首选网关、启停按钮都在这一张里，
/// 取代原来的三条 Toggle 平铺；切换方案用上面的分段控件（同一个 `profile.kind`，行为不变）。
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
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                Circle()
                    .fill(isActive ? palette.accent : palette.subText.opacity(0.45))
                    .frame(width: 9, height: 9)
                    .padding(.top, 6)
                VStack(alignment: .leading, spacing: 3) {
                    Text(kind == .pan ? "云盘直连" : (kind == .fraud ? "反诈直连" : "百度直连"))
                        .font(.headline)
                        .foregroundStyle(palette.onSchemeText)
                    Text(isActive ? "隧道已生效" : "未启动")
                        .font(.caption2)
                        .foregroundStyle(palette.onSchemeSub)
                }
                Spacer()
                if isBusy {
                    ProgressView().scaleEffect(0.7)
                } else {
                    Text(isActive ? "运行中" : "待机")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(isActive ? palette.accent : palette.onSchemeSub)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(
                            Capsule().fill(isActive ? palette.accentSoft : palette.onSchemeSub.opacity(0.12))
                        )
                }
            }

            VStack(alignment: .leading, spacing: 5) {
                Text("免流身份")
                    .font(.caption2)
                    .foregroundStyle(palette.onSchemeSub)
                Text(identity)
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundStyle(palette.onSchemeText)
                    .lineLimit(2)
                    .minimumScaleFactor(0.75)
            }

            HStack(spacing: 6) {
                chip("\(gatewayCount) 个网关")
                chip("首选 \(primaryGateway)")
                chip(kind.configFileName)
            }

        }
        .padding(15)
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

/// v90：流量环 —— 免流占比、当前速率、合计，底部带 60 秒迷你柱状图。
struct TrafficRingCard: View {
    let gatewayRate: Double
    let directRate: Double
    let gatewayBytes: Int
    let directBytes: Int
    let series: [TrafficSample]
    let palette: AppPalette

    private var total: Int { gatewayBytes + directBytes }
    private var ratio: Double {
        guard total > 0 else { return 0 }
        return Double(gatewayBytes) / Double(total)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            ZStack {
                Circle()
                    .stroke(palette.subText.opacity(0.16), lineWidth: 8)
                Circle()
                    .trim(from: 0, to: max(0.001, ratio))
                    .stroke(palette.accent, style: StrokeStyle(lineWidth: 8, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                VStack(spacing: 1) {
                    Text("\(Int((ratio * 100).rounded()))%")
                        .font(.system(size: 17, weight: .bold, design: .rounded))
                        .foregroundStyle(palette.text)
                    Text("免流")
                        .font(.system(size: 9))
                        .foregroundStyle(palette.subText)
                }
            }
            .frame(width: 78, height: 78)

            VStack(alignment: .leading, spacing: 7) {
                row("合计", TrafficFormat.bytes(total), palette.text)
                row("免流", TrafficFormat.rate(gatewayRate), palette.accent)
                row("计费", TrafficFormat.rate(directRate), palette.warn)
                miniBars
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(15)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous).fill(palette.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(palette.stroke, lineWidth: 1)
        )
    }

    private func row(_ title: String, _ value: String, _ color: Color) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(palette.subText)
            Spacer(minLength: 6)
            Text(value)
                .font(.system(.footnote, design: .rounded).weight(.semibold))
                .foregroundStyle(color)
                .lineLimit(1)
        }
    }

    /// 最近 60 个采样点（每秒一个）画成迷你柱：绿=免流、橙=计费。
    private var miniBars: some View {
        let points = Array(series.suffix(40))
        let peak = max(1, points.map { $0.gatewayRate + $0.directRate }.max() ?? 1)
        return HStack(alignment: .bottom, spacing: 1.5) {
            if points.isEmpty {
                Capsule().fill(palette.subText.opacity(0.18)).frame(height: 2)
            } else {
                ForEach(points) { sample in
                    let height = CGFloat((sample.gatewayRate + sample.directRate) / peak) * 22 + 2
                    VStack(spacing: 0) {
                        Capsule()
                            .fill(sample.directRate > sample.gatewayRate ? palette.warn.opacity(0.7) : palette.accent)
                            .frame(width: 3, height: height)
                    }
                }
            }
        }
        .frame(height: 24, alignment: .bottom)
    }
}

/// v90：外观选择（跟随系统 / 浅色 / 深色）。
struct AppearancePicker: View {
    @Binding var mode: AppearanceMode

    var body: some View {
        Picker("外观", selection: $mode) {
            ForEach(AppearanceMode.allCases) { item in
                Text(item.title).tag(item)
            }
        }
        .pickerStyle(.segmented)
    }
}

/// v91：卡片容器 —— 截图那套布局的基本单元（自定义背景 + 圆角 + 细描边 + 可选标题）。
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

/// v91：入口行 —— 图标 + 标题/副标题 + 右侧值 + 箭头，点整行触发。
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

/// v91：信息小卡（规则条数、名单条数这类一眼能看完的数字）。
struct InfoTile: View {
    let title: String
    let value: String
    var hint: String? = nil
    let palette: AppPalette

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(palette.subText)
            Text(value)
                .font(.callout.weight(.semibold))
                .foregroundStyle(palette.text)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            if let hint {
                Text(hint)
                    .font(.system(size: 10))
                    .foregroundStyle(palette.subText)
                    .lineLimit(1)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(palette.card))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(palette.stroke, lineWidth: 1))
    }
}
