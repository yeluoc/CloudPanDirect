import CommonCrypto
import Foundation

/// 联通云盘分享解析用到的常量（与 WoPan 协议层实测一致）。
enum WoShareEnv {
    static let dispatcherURL = URL(string: "https://panservice.mail.wo.cn/wohome/dispatcher")!
    static let shareClientId = "1001000035"
    /// 网页端 ClientSecret 加密 key。
    static let clientSecretKey = "XFmi9GS2hzk98jGX"
    static let iv = "wNSOYIB1k1DjY5lA"
    static let channel = "wohome"
    static let version = ""
    static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15"
    static let appVersion = "5g-h5"
}

enum WoShareError: LocalizedError {
    case cryptoFailed
    case badEnvelope(String)
    case rspFailure(code: String, desc: String)
    case decryptFailed
    case noFile
    case noDownloadURL

    var errorDescription: String? {
        switch self {
        case .cryptoFailed: return "AES 运算失败"
        case .badEnvelope(let detail): return "响应不是预期的信封结构：\(detail)"
        case .rspFailure(let code, let desc): return "接口返回 \(code)：\(desc)"
        case .decryptFailed: return "响应解密失败"
        case .noFile: return "分享里没有可下载的文件"
        case .noDownloadURL: return "接口没给下载直链"
        }
    }
}

/// MD5 / AES-128-CBC(PKCS7) 的最小实现，走系统 CommonCrypto。
enum WoCrypto {

    static func md5Hex(_ text: String) -> String {
        let data = Data(text.utf8)
        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        data.withUnsafeBytes { bytes in
            _ = CC_MD5(bytes.baseAddress, CC_LONG(data.count), &digest)
        }
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func aes(_ data: Data, key: String, iv: String, operation: CCOperation) -> Data? {
        let keyData = Data(key.utf8)
        let ivData = Data(iv.utf8)
        guard keyData.count == kCCKeySizeAES128, ivData.count == kCCBlockSizeAES128 else { return nil }

        var output = Data(count: data.count + kCCBlockSizeAES128)
        var outputLength = 0
        let status = output.withUnsafeMutableBytes { outBytes -> CCCryptorStatus in
            data.withUnsafeBytes { dataBytes -> CCCryptorStatus in
                keyData.withUnsafeBytes { keyBytes -> CCCryptorStatus in
                    ivData.withUnsafeBytes { ivBytes -> CCCryptorStatus in
                        CCCrypt(operation,
                                CCAlgorithm(kCCAlgorithmAES),
                                CCOptions(kCCOptionPKCS7Padding),
                                keyBytes.baseAddress, keyData.count,
                                ivBytes.baseAddress,
                                dataBytes.baseAddress, data.count,
                                outBytes.baseAddress, outBytes.count,
                                &outputLength)
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        output.removeSubrange(outputLength...)
        return output
    }

    static func encryptBase64(_ text: String, key: String, iv: String) -> String? {
        guard let encrypted = aes(Data(text.utf8), key: key, iv: iv, operation: CCOperation(kCCEncrypt)) else {
            return nil
        }
        return encrypted.base64EncodedString()
    }

    static func decryptBase64ToString(_ base64: String, key: String, iv: String) -> String? {
        guard let data = Data(base64Encoded: base64, options: [.ignoreUnknownCharacters]),
              let plain = aes(data, key: key, iv: iv, operation: CCOperation(kCCDecrypt)) else {
            return nil
        }
        return String(data: plain, encoding: .utf8)
    }
}

/// `dispatcher` 客户端（匿名 ClientSecret 身份；分享解析不需要登录）。
final class WoShareClient {

    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    func call(_ key: String, _ param: [String: Any]) async throws -> Any {
        let request = try makeRequest(key, param)
        let (data, _) = try await session.data(for: request)
        return try decode(data)
    }

    private func makeRequest(_ key: String, _ param: [String: Any]) throws -> URLRequest {
        let resTime = Int(Date().timeIntervalSince1970 * 1000)
        let reqSeq = Int.random(in: 10000...99999)
        let channel = WoShareEnv.channel
        let sign = WoCrypto.md5Hex("\(key)\(resTime)\(reqSeq)\(channel)\(WoShareEnv.version)")

        let json = try JSONSerialization.data(withJSONObject: param, options: [])
        guard let text = String(data: json, encoding: .utf8),
              let encrypted = WoCrypto.encryptBase64(text, key: WoShareEnv.clientSecretKey, iv: WoShareEnv.iv) else {
            throw WoShareError.cryptoFailed
        }

        let envelope: [String: Any] = [
            "header": ["key": key,
                       "resTime": resTime,
                       "reqSeq": reqSeq,
                       "channel": channel,
                       "version": WoShareEnv.version,
                       "sign": sign],
            "body": ["param": encrypted,
                     "secret": true,
                     "secretType": "ClientSecret",
                     "clientId": WoShareEnv.shareClientId]
        ]

        var request = URLRequest(url: WoShareEnv.dispatcherURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        request.setValue(WoShareEnv.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(WoShareEnv.appVersion, forHTTPHeaderField: "x-yp-app-version")
        request.setValue("https://pan.wo.cn/", forHTTPHeaderField: "Referer")
        request.httpBody = try JSONSerialization.data(withJSONObject: envelope, options: [])
        return request
    }

    private func decode(_ data: Data) throws -> Any {
        guard let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw WoShareError.badEnvelope(String(decoding: data.prefix(120), as: UTF8.self))
        }
        guard let rsp = raw["RSP"] as? [String: Any] else {
            throw WoShareError.badEnvelope(String(describing: raw.keys))
        }
        let code = String(describing: rsp["RSP_CODE"] ?? "")
        guard code == "0000" else {
            throw WoShareError.rspFailure(code: code, desc: String(describing: rsp["RSP_DESC"] ?? ""))
        }
        guard let field = rsp["DATA"] else { return [String: Any]() }
        if let text = field as? String, !text.isEmpty {
            guard let plain = WoCrypto.decryptBase64ToString(text, key: WoShareEnv.clientSecretKey, iv: WoShareEnv.iv) else {
                throw WoShareError.decryptFailed
            }
            return (try? JSONSerialization.jsonObject(with: Data(plain.utf8), options: [.fragmentsAllowed])) ?? plain
        }
        return field
    }
}

/// 把「分享链接 / 提取码 / 直链」解析成真正的下载直链。
///
/// 链路：`QueryShareInfo(shareId)` → `ShareFileDetail(shareId, shareCode)` → `GetDownloadUrl(fidList)`。
/// 每一步都往 `log` 里写一行，App 里能直接看到卡在哪一步。
enum WoShareResolver {

    struct Outcome {
        let url: URL?
        let log: [String]
    }

    static func resolve(input: String, manualCode: String) async -> Outcome {
        var log: [String] = []
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            return Outcome(url: nil, log: ["先粘贴云盘分享链接或下载直链"])
        }
        log.append("输入：\(text)")

        // 已经是直链：直接返回
        if let url = URL(string: text), let host = url.host?.lowercased(),
           host.contains("hydownload") || host.contains("download") {
            log.append("看起来已是下载直链，跳过解析")
            return Outcome(url: url, log: log)
        }

        let candidates = shareCandidates(from: text, manualCode: manualCode)
        guard !candidates.isEmpty else {
            return Outcome(url: nil, log: log + ["链接里找不到 shareId，请直接粘贴分享链接或下载直链"])
        }

        let client = WoShareClient()
        for candidate in candidates {
            log.append("尝试 shareId=\(candidate.shareId)，shareCode=\(candidate.shareCode ?? "（空）")")
            do {
                let infoValue = try await client.call("QueryShareInfo", ["shareId": candidate.shareId])
                let info = infoValue as? [String: Any] ?? [:]
                log.append("QueryShareInfo 成功：\(info["nickName"] as? String ?? "-")，失效时间 \(info["invalidTime"] as? String ?? "-")")

                let code = candidate.shareCode ?? (info["shareCode"] as? String)
                let detailValue = try await client.call("ShareFileDetail", [
                    "shareId": candidate.shareId,
                    "clientId": WoShareEnv.shareClientId,
                    "shareCode": code ?? ""
                ])
                let nodes = detailValue as? [[String: Any]] ?? []
                log.append("ShareFileDetail 返回 \(nodes.count) 个节点")
                guard let file = pickFile(from: nodes) else {
                    log.append("这一步没有文件（可能只有目录），跳过")
                    continue
                }
                let fid = (file["id"] as? String) ?? (file["fid"] as? String) ?? ""
                let name = (file["fileName"] as? String) ?? (file["name"] as? String) ?? "未命名"
                log.append("选中文件：\(name)（fid=\(fid)）")
                guard !fid.isEmpty else { continue }

                let dlValue = try await client.call("GetDownloadUrl", [
                    "clientId": WoShareEnv.shareClientId,
                    "fidList": [fid],
                    "spaceType": "-1",
                    "isWatermarkedImage": 0
                ])
                if let url = extractDownloadURL(from: dlValue) {
                    log.append("拿到直链：\(url.host ?? "")…\(url.path.suffix(24))")
                    return Outcome(url: url, log: log)
                }
                log.append("GetDownloadUrl 没有返回 downloadUrl 字段")
            } catch {
                log.append("失败：\(error.localizedDescription)")
            }
        }
        return Outcome(url: nil, log: log + ["所有解析路径都失败了"])
    }

    // MARK: - 解析辅助

    private static func shareCandidates(from text: String, manualCode: String) -> [(shareId: String, shareCode: String?)] {
        var result: [(shareId: String, shareCode: String?)] = []
        let manual = manualCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let code = manual.isEmpty ? nil : manual

        if let components = URLComponents(string: text) {
            let items = components.queryItems ?? []
            func value(_ names: [String]) -> String? {
                items.first { names.contains($0.name.lowercased()) }?.value
            }
            if let shareId = value(["shareid", "share_id", "id"]), !shareId.isEmpty {
                result.append((shareId, code ?? value(["sharecode", "share_code", "pwd", "code"])))
            }
            let segments = components.path.split(separator: "/").map(String.init).filter { !$0.isEmpty }
            if let last = segments.last, last.count >= 4,
               !result.contains(where: { $0.shareId == last }) {
                result.append((last, code ?? value(["sharecode", "share_code", "pwd", "code"])))
            }
        }

        if result.isEmpty, !text.contains("://") {
            result.append((text, code))
        }
        return result
    }

    private static func pickFile(from nodes: [[String: Any]]) -> [String: Any]? {
        if let file = nodes.first(where: { "\($0["type"] ?? "")" == "1" }) {
            return file
        }
        return nodes.first { ($0["id"] as? String)?.isEmpty == false || ($0["fid"] as? String)?.isEmpty == false }
    }

    private static func extractDownloadURL(from value: Any) -> URL? {
        var text: String?
        if let list = value as? [Any], let first = list.first as? [String: Any] {
            text = (first["downloadUrl"] as? String) ?? (first["url"] as? String)
        } else if let dict = value as? [String: Any] {
            text = (dict["downloadUrl"] as? String) ?? (dict["url"] as? String)
            if text == nil, let list = dict["list"] as? [Any], let first = list.first as? [String: Any] {
                text = (first["downloadUrl"] as? String) ?? (first["url"] as? String)
            }
        }
        guard var string = text, !string.isEmpty else { return nil }
        string = string.removingPercentEncoding ?? string
        string = string.replacingOccurrences(of: "+", with: "%2B")
        return URL(string: string)
    }
}
