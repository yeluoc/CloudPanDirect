import Foundation

// 纯逻辑层回归：用 APK 里 assets/svpn.json 的真实取值，验证改写与直连透传的判定。
// 只覆盖不依赖 Darwin 框架的文件：ProxyConfig / RuleEngine / TemplateExpander / HTTPMessage。

var failures = 0
var cases = 0

func check(_ name: String, _ actual: String, _ expected: String) {
    cases += 1
    if actual == expected {
        print("PASS  \(name)")
    } else {
        failures += 1
        print("FAIL  \(name)")
        print("  expected: \(expected.debugDescription)")
        print("  actual  : \(actual.debugDescription)")
    }
}

func checkData(_ name: String, _ actual: Data, _ expected: String) {
    check(name, String(decoding: actual, as: UTF8.self), expected)
}

let config = ProxyConfig.fallback

// 1. 配置自检与匹配域名
check("fallback 配置通过自检", "\(config.validationIssues())", "[]")
check("fallback 名称与 APK svpn.json 一致", config.name, "联通云盘直连")
check("规则点名域名", config.matchHosts.joined(separator: ","), "hydownload.pan.wo.cn")
check("模板里的 IPv4 不当成匹配域名", "\(config.matchHosts.contains("153.3.236.22"))", "false")
check("命中白名单", "\(config.matches(host: "hydownload.pan.wo.cn"))", "true")
check("命中子域名", "\(config.matches(host: "cdn.Hydownload.pan.wo.cn"))", "true")
check("不命中无关域名", "\(config.matches(host: "api.example.com"))", "false")

// 2. 无关主机的明文 HTTP：直连透传，不做任何改写（v4 会把它打到免流 IP 上）
let httpDecision = RuleEngine.decide(host: "api.example.com", port: 80, isConnect: false, config: config)
check("未命中 → 透传标记", "\(httpDecision.isPassThrough)", "true")
check("未命中 → 上游仍是原目标", "\(httpDecision.upstreamHost):\(httpDecision.upstreamPort)", "api.example.com:80")

let httpHead = HTTPHeadParser.parse(Data("GET http://api.example.com/a/b?c=1 HTTP/1.1\r\nHost: api.example.com\r\nProxy-Connection: keep-alive\r\nUser-Agent: CloudPan/1.0\r\nAccept: */*\r\n\r\n".utf8))!
checkData(
    "透传请求改成 origin-form 并丢掉 Proxy-Connection",
    HTTPRewriter.passThrough(original: httpHead),
    "GET /a/b?c=1 HTTP/1.1\r\n"
    + "Host: api.example.com\r\n"
    + "User-Agent: CloudPan/1.0\r\n"
    + "Accept: */*\r\n\r\n"
)

// 3. 命中白名单的 CONNECT：改投 220.181.7.1:443，TLS 原样透传
let httpsDecision = RuleEngine.decide(host: "hydownload.pan.wo.cn", port: 443, isConnect: true, config: config)
check("命中 → 改写标记", "\(httpsDecision.isPassThrough)", "false")
check("命中 → upstream", "\(httpsDecision.upstreamHost):\(httpsDecision.upstreamPort)", "220.181.7.1:443")
checkData(
    "HTTPS 模板展开（保留路径）",
    Data(TemplateExpander.expand(httpsDecision.template,
                                 method: "GET",
                                 authority: httpsDecision.authority,
                                 path: "/v2/file/list?dir=0",
                                 version: "HTTP/1.1").utf8),
    "GET http://220.181.7.1:443@hydownload.pan.wo.cn/v2/file/list?dir=0 HTTP/1.1\r\n"
)

// 4. 未命中的 CONNECT 必须直连——这是「开了隧道全网没网」的根因回归用例
let otherConnect = RuleEngine.decide(host: "www.baidu.com", port: 443, isConnect: true, config: config)
check("未命中 CONNECT → 透传", "\(otherConnect.isPassThrough)", "true")
check("未命中 CONNECT → 不劫持到免流 IP", "\(otherConnect.upstreamHost):\(otherConnect.upstreamPort)", "www.baidu.com:443")

// 5. 白名单主机的明文请求仍按 https 模板改写（与 Android 侧一致）
let whitelistPlain = RuleEngine.decide(host: "hydownload.pan.wo.cn", port: 80, isConnect: false, config: config)
check("白名单域名走 https 模板", "\(whitelistPlain.upstreamHost):\(whitelistPlain.upstreamPort)", "220.181.7.1:443")

// 6. 模板与地址解析
check("白名单域名", ProxyConfig.whitelistHost(inTemplate: config.core.https.first) ?? "nil", "hydownload.pan.wo.cn")
check("绝对形式提取路径", TemplateExpander.pathAndQuery(from: "http://153.3.236.22:443/a/b?c=1"), "/a/b?c=1")
check("CONNECT 目标拆解", {
    let parts = TemplateExpander.splitAuthority("hydownload.pan.wo.cn:443", defaultPort: 443)
    return "\(parts.host):\(parts.port)"
}(), "hydownload.pan.wo.cn:443")
check("无端口 authority 用默认端口", {
    let parts = TemplateExpander.splitAuthority("hydownload.pan.wo.cn", defaultPort: 443)
    return "\(parts.host):\(parts.port)"
}(), "hydownload.pan.wo.cn:443")

// 7. 头块解析边界
check("未收满头块返回 nil", "\(HTTPHeadParser.headerBlockLength(in: Data("GET / HTTP/1.1\r\nHost: a\r\n".utf8)) == nil)", "true")
check("CRLFCRLF 头块长度", "\(HTTPHeadParser.headerBlockLength(in: Data("GET / HTTP/1.1\r\nHost: a\r\n\r\nBODY".utf8)) ?? -1)", "27")
check("请求行带 3 段才解析成功", "\(HTTPHeadParser.parse(Data("GET /\r\n\r\n".utf8)) == nil)", "true")

// 8. 代理范围解码：新键优先，旧布尔键兼容
check("scope 字符串解码", ProxyScope.decode("all")?.rawValue ?? "nil", "all")
check("scope 旧布尔解码", ProxyScope.decode(true)?.rawValue ?? "nil", "all")
check("scope 未知值回 nil", "\(ProxyScope.decode("weird") == nil)", "true")

// 9. 免流网关（云盘直连，取自 Mihomo X v1.9.82）
let gw = GatewayPolicy.cloudPanDirect
// v87：期望值对齐 v42 之后的策略——云盘官方 220.181.7.1 提到首位，出口共 6 个。
// 这三条在接入 CI 前一直按 v41 的 5 个出口写，属测试过时，不是实现回归。
check("网关数量", "\(gw.servers.count)", "6")
check("网关首选", gw.servers[0].host, "220.181.7.1")
check("网关最后一个", gw.servers[5].host, "39.156.69.198")
check("网关伪装主机", gw.pathHost, "hydownload.pan.wo.cn")

let gwDecision = RuleEngine.decide(host: "hydownload.pan.wo.cn", port: 443, isConnect: true, config: config, gateway: gw)
check("命中网关 → mode", gwDecision.mode.rawValue, "gateway")
check("命中网关 → upstream 仍是原域名", "\(gwDecision.upstreamHost):\(gwDecision.upstreamPort)", "hydownload.pan.wo.cn:443")
checkData("网关握手报文（del_host = true 时不写 Host）",
          GatewayHandshake.connectRequest(host: gw.pathHost, port: 443, delHost: gw.delHost),
          "CONNECT hydownload.pan.wo.cn:443 HTTP/1.1\r\n\r\n")
checkData("网关握手报文（del_host = false 时带 Host）",
          GatewayHandshake.connectRequest(host: gw.pathHost, port: 443, delHost: false),
          "CONNECT hydownload.pan.wo.cn:443 HTTP/1.1\r\nHost: hydownload.pan.wo.cn:443\r\n\r\n")
check("200 状态解析", "\(GatewayHandshake.statusCode(in: Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8)) ?? -1)", "200")
check("403 状态解析", "\(GatewayHandshake.statusCode(in: Data("HTTP/1.1 403 Forbidden\r\n\r\n".utf8)) ?? -1)", "403")
check("非 HTTP 响应返回 nil", "\(GatewayHandshake.statusCode(in: Data([0x16, 0x03, 0x01])) == nil)", "true")

let gwOff = RuleEngine.decide(host: "hydownload.pan.wo.cn", port: 443, isConnect: true, config: config)
check("关掉网关 → 退回改头直连", gwOff.mode.rawValue, "rewrite")
let gwUnmatched = RuleEngine.decide(host: "www.baidu.com", port: 443, isConnect: true, config: config, gateway: gw)
check("未命中域名 → 仍直连，不走网关", gwUnmatched.mode.rawValue, "passthrough")

// 10. v88：百度直连 —— 免流身份走固定请求头（Host 153.3.236.22:443 + X-T5-Auth），不是 `@` 后缀
let baidu = GatewayPolicy.baiduDirect
check("百度出口数量", "\(baidu.servers.count)", "17")
check("百度首选出口", baidu.servers[0].host, "180.101.50.208")
check("百度末位出口", baidu.servers[16].host, "39.156.69.198")
check("百度没有 @后缀", baidu.activeSuffix, "")
check("百度固定请求头", (baidu.identityHeaders ?? []).joined(separator: "|"),
      "Host: 153.3.236.22:443|X-T5-Auth: 683556433")
checkData("百度握手报文（CONNECT 不带后缀，带固定头）",
          GatewayHandshake.connectRequest(host: "www.baidu.com", port: 443, suffix: baidu.pathHost,
                                          delHost: baidu.delHost, identityHeaders: baidu.identityHeaders),
          "CONNECT www.baidu.com:443 HTTP/1.1\r\nHost: 153.3.236.22:443\r\nX-T5-Auth: 683556433\r\n\r\n")

let baiduConfig = ProxyConfig.baidu()
check("百度配置通过自检", "\(baiduConfig.validationIssues())", "[]")
check("百度点名 www.baidu.com", "\(baiduConfig.matches(host: "www.baidu.com"))", "true")
check("百度点名子域 x.bcebos.com", "\(baiduConfig.matches(host: "x.bcebos.com"))", "true")
check("百度不改写无关域名", "\(baiduConfig.matches(host: "api.example.com"))", "false")
check("百度模板里没有 @后缀", "\(ProxyConfig.whitelistHost(inTemplate: baiduConfig.core.https.first) ?? "nil")", "nil")
let baiduHit = RuleEngine.decide(host: "www.baidu.com", port: 443, isConnect: true,
                                 config: baiduConfig, gateway: baidu)
check("百度命中 → 走网关", baiduHit.mode.rawValue, "gateway")

// 11. v88：直连名单按方案分三份，键与默认值互不串
check("三份名单键", [DirectAllowlist.storageKey(for: .pan),
                     DirectAllowlist.storageKey(for: .fraud),
                     DirectAllowlist.storageKey(for: .baidu)].joined(separator: "|"),
      "direct.allowlist|direct.allowlist.fraud|direct.allowlist.baidu")
check("云盘预置名单", DirectAllowlist.builtInDefaults(for: .pan).joined(separator: ","), "bcebos.com,baidubce.com")
check("反诈名单默认空", "\(DirectAllowlist.builtInDefaults(for: .fraud).isEmpty)", "true")
check("百度名单默认空", "\(DirectAllowlist.builtInDefaults(for: .baidu).isEmpty)", "true")
check("名单后缀匹配", "\(DirectAllowlist.matches("x.bcebos.com", in: ["bcebos.com"]))", "true")

// 12. v102u：App Group 解析 —— 描述文件可同时授权多个组，必须优先取期望的那组，不能盲取第一组
check("多组优先取 Info.plist 指定的组",
      AppGroup.selectGroup(from: ["group.df.5", "group.df.2", "group.df.1"], preferred: "group.df.1") ?? "nil",
      "group.df.1")
check("期望组不在列表时回退第一组",
      AppGroup.selectGroup(from: ["group.a", "group.b"], preferred: "group.c") ?? "nil",
      "group.a")
check("空组列表返回 nil", "\(AppGroup.selectGroup(from: []) == nil)", "true")
check("空白组名被忽略",
      AppGroup.selectGroup(from: ["  ", " group.real "], preferred: nil) ?? "nil",
      "group.real")
check("未指定优先组时取第一组",
      AppGroup.selectGroup(from: ["group.5b8c7c11a4d1.16", "group.5b8c7c11a4d1.17"]) ?? "nil",
      "group.5b8c7c11a4d1.16")
// v102v：多组探测的候选顺序 —— Info.plist 指定组优先，其后按描述文件授权顺序补齐并去重
check("候选组顺序：Info.plist 优先 + 描述文件补齐",
      AppGroup.candidateGroups(configured: "group.c",
                               profileGroups: ["group.a", "group.b", "group.c", " group.d ", ""]).joined(separator: ","),
      "group.c,group.a,group.b,group.d")
check("候选组顺序：无配置时按描述文件顺序",
      AppGroup.candidateGroups(configured: nil, profileGroups: ["group.16", "group.17"]).joined(separator: ","),
      "group.16,group.17")
check("候选组顺序：都为空时为空",
      "\(AppGroup.candidateGroups(configured: nil, profileGroups: []).isEmpty)",
      "true")

print("\n\(cases - failures)/\(cases) passed")
exit(failures == 0 ? 0 : 1)
