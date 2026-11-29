import Foundation

/// 已解析的 HTTP 请求头块。
public struct HTTPRequestHead {
    public let method: String
    public let target: String
    public let version: String
    public let headers: [(name: String, value: String)]
    /// 头块占用的字节数（含结尾的空行）。
    public let byteCount: Int
}

public enum HTTPHeadParser {

    /// 单个请求头块的上限，超过即判定为异常流量并关闭会话。
    public static let maxHeaderBytes = 64 * 1024

    private static let terminator = Data([0x0D, 0x0A, 0x0D, 0x0A])

    /// 返回头块结束位置（含 CRLFCRLF）；未收满时返回 nil。
    public static func headerBlockLength(in data: Data) -> Int? {
        guard let range = data.range(of: terminator) else { return nil }
        return data.distance(from: data.startIndex, to: range.upperBound)
    }

    public static func parse(_ data: Data) -> HTTPRequestHead? {
        guard let length = headerBlockLength(in: data) else { return nil }
        let headData = data.prefix(length)
        guard let text = String(data: headData, encoding: .utf8) else { return nil }

        var lines = text.components(separatedBy: "\r\n")
        while let last = lines.last, last.isEmpty {
            lines.removeLast()
        }
        guard let requestLine = lines.first else { return nil }

        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 3 else { return nil }
        let method = String(parts[0])
        let target = String(parts[1])
        let version = String(parts[2])

        var headers: [(name: String, value: String)] = []
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if !name.isEmpty {
                headers.append((name: name, value: value))
            }
        }
        return HTTPRequestHead(method: method, target: target, version: version, headers: headers, byteCount: length)
    }
}

/// 按配置模板重写请求头块：先按模板生成新的请求行与注入头，
/// 再把原始请求里被 `del` 点名的头、以及与新注入头同名的头去掉，避免重复。
public enum HTTPRewriter {

    public static let connectEstablishedResponse = Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8)

    public static func rewrite(original: HTTPRequestHead,
                               template: String,
                               authority: String,
                               deletedHeaderNames: Set<String>) -> Data {
        let path = TemplateExpander.pathAndQuery(from: original.target)
        let expanded = TemplateExpander.expand(
            template,
            method: original.method,
            authority: authority,
            path: path,
            version: original.version
        )

        var lines = expanded.components(separatedBy: "\r\n")
        while let last = lines.last, last.isEmpty {
            lines.removeLast()
        }
        guard let requestLine = lines.first else {
            return Data("\(original.method) \(path) \(original.version)\r\n\r\n".utf8)
        }

        var injectedHeaders: [(name: String, value: String)] = []
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if !name.isEmpty {
                injectedHeaders.append((name: name, value: value))
            }
        }

        let deleted = Set(deletedHeaderNames.map { $0.lowercased() })
        let injectedNames = Set(injectedHeaders.map { $0.name.lowercased() })

        var output = requestLine + "\r\n"
        for header in original.headers {
            let key = header.name.lowercased()
            if deleted.contains(key) || injectedNames.contains(key) { continue }
            output += "\(header.name): \(header.value)\r\n"
        }
        for header in injectedHeaders {
            output += "\(header.name): \(header.value)\r\n"
        }
        output += "\r\n"
        return Data(output.utf8)
    }

    /// 直连透传：把绝对形式目标改成 origin-form（`/path?query`），其余请求头原样保留。
    /// 只额外丢掉代理专用头 `Proxy-Connection`，避免被上游服务器当成异常头。
    public static func passThrough(original: HTTPRequestHead) -> Data {
        let path = TemplateExpander.pathAndQuery(from: original.target)
        var output = "\(original.method) \(path) \(original.version)\r\n"
        for header in original.headers {
            if header.name.caseInsensitiveCompare("Proxy-Connection") == .orderedSame { continue }
            output += "\(header.name): \(header.value)\r\n"
        }
        output += "\r\n"
        return Data(output.utf8)
    }
}