# CloudPanDirect（iOS）

把 Android 端「安卓无root一键免流云盘直连」的行为在 iOS 上重建的工程。原始 APK 是纯原生
Android 实现（`classes.dex` + `VpnService`），不存在可复用的跨平台源码，因此这里不是
「格式转换」，而是按同一套规则重写的 iOS 版本：桥接方式从 `VpnService` 换成
`NetworkExtension`，规则来源仍是同一份 `svpn.json`。

## 目录结构

```
CloudPanDirect/
├── CloudPanDirect.xcodeproj/           # 工程文件 + 共享 scheme
├── App/                                # 宿主 App（SwiftUI）
│   ├── CloudPanDirectApp.swift
│   ├── ContentView.swift               # 状态、开关、规则摘要、配置编辑
│   ├── TunnelController.swift          # NETunnelProviderManager 安装/启停/状态观察
│   ├── Info.plist
│   └── CloudPanDirect.entitlements     # App Group
├── Tunnel/                             # 网络扩展 target
│   ├── PacketTunnelProvider.swift      # 隧道与系统网络设置
│   ├── Info.plist                      # NSExtension: packet-tunnel
│   └── CloudPanDirectTunnel.entitlements# packet-tunnel-provider + App Group
├── Shared/                             # 两个 target 共用
│   ├── ProxyConfig.swift               # 与 svpn.json 同构的模型 + 校验
│   ├── ConfigStore.swift               # App Group 读写、原始 JSON 编辑器支持、日志
│   ├── TemplateExpander.swift          # [M]/[H]/[U]/[V] 模板展开与目标规范化
│   ├── RuleEngine.swift                # 规则匹配、绝对地址解析、摘要
│   ├── HTTPMessage.swift               # 请求头解析与改写
│   └── LocalProxyServer.swift          # 本地 HTTP/HTTPS 代理（CONNECT 透传 + 明文改写）
├── Resources/svpn.json                 # 与 APK 内文件一致的默认配置
├── docs/                               # 编译、签名与侧载说明（含《付费开发者账号签名指南.md》）
├── scripts/build-ipa.sh                # 本地一键：p12 + 两份 profile → IPA
├── scripts/check-signing-assets.sh     # 签名材料一致性预检（证书/profile/Team/能力/类型）
├── scripts/push-signing-secrets.sh      # 预检通过后编码并写入 GitHub Secrets
└── .github/workflows/build-ipa.yml     # 手动签名 / API Key 自动签名 / 未签名三模式
```

## 数据通路

```
App 进程 ──(NETunnelProviderManager)──► PacketTunnelProvider（扩展进程）
                                            ├── LocalProxyServer  127.0.0.1:7078
                                            └── setTunnelNetworkSettings
                                                  ├── DNS = core.dns.server（119.29.29.29）
                                                  └── proxySettings = 上面的本地代理
App 发出的 HTTP/HTTPS ──► 本地代理 ──► 命中规则：改写后发往规则对端
                                   └──► 未命中：原样直连
```

**路由永不接管**（`includedRoutes` 空、默认路由收进 `excludedRoutes`），隧道只负责下发
DNS 与系统代理；「接管」通过调整代理作用范围实现（仅规则域名 / 全部网页流量）。
这样打开隧道不会断网，代价是绕过系统代理的流量（HTTP/3、自定义协议）不会免流。

采用「代理接管」而不是「逐包重写」。Android 侧用 `VpnService` 直接接管 IP 包；iOS 侧若照搬，
需要在扩展里自己实现用户态 TCP 协议栈（握手、序号、重排），复杂度和崩溃面都远高于代理方案。
代理方案把同样的改写逻辑放在应用层，规则逐条等价，且不需要维护协议栈。

## 规则映射（逐条对照 `assets/svpn.json`）

| svpn.json | iOS 实现位置 | 行为 |
| --- | --- | --- |
| `core.dns.server` = `119.29.29.29` | `PacketTunnelProvider.makeNetworkSettings` | 通过 `NEDNSSettings` 下发为隧道 DNS |
| `core.http.*`，`del = Host,X-Online-Host,X-T5-Auth`，`first` 注入 `Host: 153.3.236.22` 与 `X-T5-Auth: 683556433` | `RuleEngine` + `HTTPRewriter` | 明文请求先按模板生成新请求行与注入头，再删除原始 `Host`/`X-Online-Host`/`X-T5-Auth`，对端为 `http.ip`（为空则原始域名）`:` `http.port` |
| `core.https.*`，`ip = 220.181.7.1`、`port = 443`、`first` 为 `[M] [H]@hydownload.pan.wo.cn [V]` | `RuleEngine` + `LocalProxyServer` | 443 的 CONNECT 隧道原样透传 TLS，只把对端改投 `220.181.7.1:443`；明文落到 443 时按模板改写为 `http://220.181.7.1:443@hydownload.pan.wo.cn/...` 形式。模板不含 `[U]`，展开后由 `ensurePath` 把原始路径补回，避免所有请求退化成根路径 |

`svpn.json` 换掉后无需改代码：App 首页「编辑配置文件」直接改 JSON，保存时校验 DNS 合法性、
端口区间、模板非空，写入 App Group 后下次连接生效。

## 环境要求

- macOS + Xcode 15 及以上（iOS 15.0 起可运行）
- 签名需要 **付费 Apple Developer Program**（$99/年）：`packet-tunnel-provider` 能力挂在
  App ID 的 Network Extensions 里，免费个人账号无法启用，详见 `编译成IPA与自签侧载.md`（与本文件同目录）
- 真机测试；模拟器不支持 NetworkExtension

## 快速开始

1. 打开 `CloudPanDirect.xcodeproj`，两个 target 的 Signing & Capabilities 里选中你的 Team。
2. 把 Bundle ID 改成你自己的：App `com.zaka.baidudirect`、扩展 `com.zaka.baidudirect.tunnel`，
   扩展 Bundle ID 必须是 App 的加后缀形式。
3. 两个 target 都启用 App Groups，组名与 `AppGroup.identifier`（`group.com.zaka.baidudirect`）一致；
   如果 Xcode 提示该组不可用，改成 `group.<你的TeamID>.baidudirect` 并同步修改代码里的常量与
   两份 entitlements。
4. 扩展 target 确认已启用 Network Extensions（Packet Tunnel）。
5. 真机运行 App → 允许添加 VPN 配置 → 打开开关 → 系统状态栏出现 VPN 图标。

## 已知限制

- 只覆盖走系统代理设置的应用（`URLSession`/CFNetwork 及遵循系统代理的库）。自带网络栈、
  直连 IP 的应用不经过本地代理，这与 Android 侧「全部 IP 流量」的行为不同。
- 不解密 TLS：HTTPS 只做对端重定向与 TLS 透传，不做证书替换，因此不需要安装根证书。
- 本工程在 Linux 沙箱内完成，环境没有 macOS/Xcode，**iOS 目标未做编译与真机验证**；纯逻辑层已用
  Swift 5.10 在 Linux 上编译并跑过回归（见下节），UI 与 NetworkExtension 部分仍需首次真机验证；
  首次构建时请留意签名相关报错，按 `编译成IPA与自签侧载.md`（与本文件同目录）的排错表处理。

## 验证状态

| 项目 | 方式 | 结果 |
| --- | --- | --- |
| `Shared` 纯逻辑层（配置模型、规则匹配、模板展开、请求改写） | Swift 5.10.1（Linux）编译 | 通过 |
| 规则回归 17 条用例 | `tests/RuleRegression`，用 APK 内 `assets/svpn.json` 真实取值逐字节比对 | 17/17 通过 |
| 全量 `.swift` 语法解析 | `swiftc -parse` | 无语法错误 |
| plist / entitlements / pbxproj 一致性 | 脚本核对 Bundle ID、App Group、扩展点、`.appex` 嵌入 | 全部一致 |
| `scripts/build-ipa.sh`、workflow YAML | `bash -n`、YAML 解析 | 通过 |
| `scripts/check-signing-assets.sh` | 合成证书 + 合成描述文件的 7 组用例（正常/错 Team/缺 NE/缺 App Group/过期/类型不匹配/p12 密码错） | 7/7 判定正确 |
| iOS 编译、签名、真机运行 | 需要 macOS + Xcode | 未验证 |

回归用例可在 macOS 上直接重跑：

```bash
./tests/RuleRegression/run.sh
```

修复记录：`Shared/ProxyConfig.swift` 的 `validationIssues()` 调用了同类静态方法却漏写 `Self.`，
Xcode 会直接报 *static member 'isValidIPv4' cannot be used on instance of type 'ProxyConfig'*。
本次回归把该问题暴露出来并已修好，否则工程第一次编译就会失败。