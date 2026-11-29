import Foundation

// 纯逻辑层回归：用 APK 里 assets/svpn.json 的真实取值，验证改写结果逐字节正确。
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

// 1. 配置自检
check("fallback 配置通过自检", "\(config.validationIssues())", "[]")
check("fallback 名称与 APK svpn.json 一致", config.name, "联通云盘直连")

// 2. 明文 HTTP 走 core.http：ip 为空 → 对端仍是原始域名，端口取 http.port
let httpDecision = RuleEngine.decide(host: "api.example.com", port: 80, isConnect: false, config: config)
check("HTTP 决策 upstream", "\(httpDecision.upstreamHost):\(httpDecision.upstreamPort)", "api.example.com:443")
check("HTTP 决策 authority", httpDecision.authority, "api.example.com:443")
check("HTTP 决策删除头", httpDecision.deletedHeaderNames.sorted().joined(separator: ","), "Host,X-Online-Host,X-T5-Auth")

let httpHead = HTTPHeadParser.parse(Data("GET http://api.example.com/a/b?c=1 HTTP/1.1\r\nHost: api.example.com\r\nX-T5-Auth: stale-value\r\nUser-Agent: CloudPan/1.0\r\nAccept: */*\r\n\r\n".utf8))!
let httpRewritten = HTTPRewriter.rewrite(
    original: httpHead,
    template: httpDecision.template,
    authority: httpDecision.authority,
    deletedHeaderNames: httpDecision.deletedHeaderNames
)
checkData(
    "HTTP 请求改写结果",
    httpRewritten,
    "GET http://api.example.com:443/a/b?c=1 HTTP/1.1\r\n"
    + "User-Agent: CloudPan/1.0\r\n"
    + "Accept: */*\r\n"
    + "Host: 153.3.236.22\r\n"
    + "X-T5-Auth: 683556433\r\n\r\n"
)

// 3. CONNECT / 443 走 core.https：改投 220.181.7.1:443，模板保留白名单域名与路径
let httpsDecision = RuleEngine.decide(host: "hydownload.pan.wo.cn", port: 443, isConnect: true, config: config)
check("HTTPS 决策 upstream", "\(httpsDecision.upstreamHost):\(httpsDecision.upstreamPort)", "220.181.7.1:443")
checkData(
    "HTTPS 模板展开（保留路径）",
    Data(TemplateExpander.expand(httpsDecision.template,
                                 method: "GET",
                                 authority: httpsDecision.authority,
                                 path: "/v2/file/list?dir=0",
                                 version: "HTTP/1.1").utf8),
    "GET http://220.181.7.1:443@hydownload.pan.wo.cn/v2/file/list?dir=0 HTTP/1.1\r\n"
)

// 4. 白名单域名命中：即便不是 CONNECT，也按 https 模板改写（与文档描述一致）
let whitelistPlain = RuleEngine.decide(host: "hydownload.pan.wo.cn", port: 80, isConnect: false, config: config)
check("白名单域名走 https 模板", "\(whitelistPlain.upstreamHost):\(whitelistPlain.upstreamPort)", "220.181.7.1:443")
check("端口 443 的明文请求走 https 规则",
      "\(RuleEngine.decide(host: "other.example.com", port: 443, isConnect: false, config: config).upstreamHost)",
      "220.181.7.1")

// 5. 模板与地址解析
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

// 6. 头块解析边界
check("未收满头块返回 nil", "\(HTTPHeadParser.headerBlockLength(in: Data("GET / HTTP/1.1\r\nHost: a\r\n".utf8)) == nil)", "true")
check("CRLFCRLF 头块长度", "\(HTTPHeadParser.headerBlockLength(in: Data("GET / HTTP/1.1\r\nHost: a\r\n\r\nBODY".utf8)) ?? -1)", "27")
check("请求行带 3 段才解析成功", "\(HTTPHeadParser.parse(Data("GET /\r\n\r\n".utf8)) == nil)", "true")

print("\n\(cases - failures)/\(cases) passed")
exit(failures == 0 ? 0 : 1)