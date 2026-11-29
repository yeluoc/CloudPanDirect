# 规则层回归

只编译 `Shared/` 里不依赖 UIKit / NetworkExtension 的四个文件，用 APK 内 `assets/svpn.json`
的真实取值做逐字节比对，验证「改写成什么样」这件事本身没写错：

- `ProxyConfig`：配置模型与自检；
- `RuleEngine`：HTTP / HTTPS 规则命中、对端与端口；
- `TemplateExpander`：`[M]/[H]/[U]/[V]` 展开、`[H]@白名单域名` 的路径回填；
- `HTTPMessage`：请求头解析与改写（删 `Host`/`X-Online-Host`/`X-T5-Auth`，注入 `Host: 153.3.236.22`
  与 `X-T5-Auth: 683556433`）。

跑法：

```bash
./tests/RuleRegression/run.sh
```

覆盖不到的部分：SwiftUI 界面、`NETunnelProviderManager` 启停、`NEPacketTunnelNetworkSettings`
下发、`NWListener` 监听与双向透传——这些必须上真机验证。