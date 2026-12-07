import Foundation

// MARK: - 极简 HTTP 请求解析

/// 网关 HTTP 协议解析错误，非法请求头统一映射为 400 Bad Request 语义。
public enum GatewayHTTPParseError: Error, Equatable, Sendable {
    case malformedRequestLine
    case invalidHeaderEncoding
    case invalidContentLength(String)
    case unsupportedTransferEncoding
    case duplicateHeader(String)
    case emptySecurityHeader(String)

    public var httpStatusCode: Int {
        400
    }

    public var reasonPhrase: String {
        switch self {
        case .malformedRequestLine:
            return "Bad Request: malformed request line"
        case .invalidHeaderEncoding:
            return "Bad Request: invalid header encoding"
        case .invalidContentLength:
            return "Bad Request: invalid Content-Length"
        case .unsupportedTransferEncoding:
            return "Bad Request: Transfer-Encoding is not supported"
        case .duplicateHeader(let headerName):
            return "Bad Request: duplicate \(headerName) header"
        case .emptySecurityHeader(let headerName):
            return "Bad Request: empty \(headerName) header"
        }
    }
}

/// 网关 HTTP 缓冲区增量解析结果。
public enum GatewayHTTPParseOutcome: Equatable, Sendable {
    case incomplete
    case complete(GatewayHTTPRequest)
    case failure(GatewayHTTPParseError)
}

public struct GatewayHTTPRequest: Sendable, Equatable {
    public let method: String
    public let path: String
    public let headers: [String: String]
    public let body: Data

    public init(method: String, path: String, headers: [String: String], body: Data) {
        self.method = method
        self.path = path
        self.headers = headers
        self.body = body
    }

    /// 从累积缓冲区解析 HTTP 请求，区分未收齐、完整请求与协议格式错误（400 Bad Request）。
    public static func parseResult(_ buffer: Data) -> GatewayHTTPParseOutcome {
        let sep = Data("\r\n\r\n".utf8)
        guard let headerEnd = buffer.range(of: sep) else { return .incomplete }
        let headerData = buffer.subdata(in: buffer.startIndex..<headerEnd.lowerBound)
        guard let headerText = String(data: headerData, encoding: .utf8) else {
            return .failure(.invalidHeaderEncoding)
        }

        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            return .failure(.malformedRequestLine)
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            return .failure(.malformedRequestLine)
        }

        var headers: [String: String] = [:]
        var parsedContentLength: Int?
        let singletonSecurityHeaders: Set<String> = ["origin", "referer", "authorization", "host"]
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else {
                return .failure(.malformedRequestLine)
            }
            let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            guard !k.isEmpty else {
                return .failure(.malformedRequestLine)
            }
            if k == "transfer-encoding" {
                return .failure(.unsupportedTransferEncoding)
            }
            if singletonSecurityHeaders.contains(k), headers[k] != nil {
                return .failure(.duplicateHeader(k))
            }
            let rawValue = String(line[line.index(after: colon)...])
            let v = rawValue.trimmingCharacters(in: .whitespaces)
            if (k == "origin" || k == "referer"), v.isEmpty {
                return .failure(.emptySecurityHeader(k))
            }
            if k == "content-length" {
                guard let strictLength = parseStrictContentLength(rawValue) else {
                    return .failure(.invalidContentLength(v))
                }
                if let existingLength = parsedContentLength, existingLength != strictLength {
                    return .failure(.invalidContentLength(v))
                }
                parsedContentLength = strictLength
            }
            headers[k] = v
        }

        let bodyStart = headerEnd.upperBound
        let contentLength = parsedContentLength ?? 0
        let available = buffer.distance(from: bodyStart, to: buffer.endIndex)
        guard available >= contentLength else { return .incomplete }
        let body = contentLength > 0
            ? buffer.subdata(in: bodyStart..<buffer.index(bodyStart, offsetBy: contentLength))
            : Data()
        return .complete(GatewayHTTPRequest(
            method: String(parts[0]),
            path: String(parts[1]),
            headers: headers,
            body: body
        ))
    }

    /// 从累积缓冲区解析 HTTP 请求；请求头/请求体未收齐或协议非法时返回 nil。
    public static func parse(_ buffer: Data) -> GatewayHTTPRequest? {
        guard case .complete(let request) = parseResult(buffer) else {
            return nil
        }
        return request
    }

    /// 严格解析 Content-Length：去除首尾空白后必须非空、全为 ASCII 数字且不溢出 Int。
    private static func parseStrictContentLength(_ rawValue: String) -> Int? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let allASCIIDigits = trimmed.unicodeScalars.allSatisfy { scalar in
            scalar.value >= 0x30 && scalar.value <= 0x39
        }
        guard allASCIIDigits, let value = Int(trimmed), value >= 0 else {
            return nil
        }
        return value
    }
}

// MARK: - 配对来源策略与设备模型

public enum PairOriginPolicy: Sendable {
    public static func allows(origin: String?, referer: String?) -> Bool {
        isAllowedLoopbackOrigin(origin) && isAllowedLoopbackReferer(referer)
    }

    public static func isAllowedLoopbackOrigin(_ value: String?) -> Bool {
        isAllowedLoopbackURLHeader(value, allowPathAndQuery: false)
    }

    public static func isAllowedLoopbackReferer(_ value: String?) -> Bool {
        isAllowedLoopbackURLHeader(value, allowPathAndQuery: true)
    }

    private static func isAllowedLoopbackURLHeader(_ value: String?, allowPathAndQuery: Bool) -> Bool {
        guard let value else { return true }
        if value.isEmpty { return true }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              components.user == nil,
              components.password == nil,
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let rawHost = components.host?.lowercased(),
              !rawHost.isEmpty else {
            return false
        }
        if !allowPathAndQuery {
            guard components.path.isEmpty,
                  components.query == nil,
                  components.fragment == nil else {
                return false
            }
        }
        let host: String
        if rawHost.hasPrefix("[") && rawHost.hasSuffix("]") {
            host = String(rawHost.dropFirst().dropLast())
        } else {
            host = rawHost
        }
        return host == "localhost" || host == "127.0.0.1" || host == "::1"
    }
}

/// 已配对设备元数据模型。令牌仅保存于钥匙串，CodingKeys 刻意排除 token。
public struct PairedDevice: Identifiable, Sendable, Hashable, Codable {
    public let id: String
    public let name: String
    public let pairedAt: Date
    public var lastSeenAt: Date? = nil
    public var token: String = ""

    public init(id: String, name: String, pairedAt: Date, lastSeenAt: Date? = nil, token: String = "") {
        self.id = id
        self.name = name
        self.pairedAt = pairedAt
        self.lastSeenAt = lastSeenAt
        self.token = token
    }

    public enum CodingKeys: String, CodingKey {
        case id, name, pairedAt, lastSeenAt
    }
}

// MARK: - 请求体读写辅助

public enum GatewayBody: Sendable {
    /// 读取 chat 请求体中的 model 字段。
    public static func model(_ body: Data) -> String? {
        (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["model"] as? String
    }

    /// 将请求体中的 model 改写为去掉 provider 前缀的裸名。
    public static func rewriteModel(_ body: Data, to model: String) -> Data {
        guard var json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return body }
        json["model"] = model
        return (try? JSONSerialization.data(withJSONObject: json)) ?? body
    }

    /// 读取最后一条用户消息文本。
    public static func lastUserContent(_ body: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let msgs = json["messages"] as? [[String: Any]] else { return nil }
        return msgs.last(where: { ($0["role"] as? String) == "user" })?["content"] as? String
    }

    /// 读取配对请求中的设备名称。
    public static func deviceName(_ body: Data) -> String? {
        (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["name"] as? String
    }
}

// MARK: - 网关四大接口强类型传输模型

public struct GatewayPairRequest: Codable, Equatable, Sendable {
    public let name: String

    public init(name: String) {
        self.name = name
    }
}

public struct GatewayPairResponse: Codable, Equatable, Sendable {
    public let token: String

    public init(token: String) {
        self.token = token
    }
}

public struct GatewayErrorResponse: Codable, Equatable, Sendable {
    public let error: String

    public init(error: String) {
        self.error = error
    }
}

public struct GatewayModelsListResponse: Codable, Equatable, Sendable {
    public let object: String
    public let data: [GatewayModelItem]

    public init(object: String = "list", data: [GatewayModelItem]) {
        self.object = object
        self.data = data
    }
}

public struct GatewayModelItem: Codable, Equatable, Sendable {
    public let id: String
    public let object: String
    public let ownedBy: String
    public let displayName: String?

    public init(id: String, object: String = "model", ownedBy: String, displayName: String? = nil) {
        self.id = id
        self.object = object
        self.ownedBy = ownedBy
        self.displayName = displayName
    }

    public enum CodingKeys: String, CodingKey {
        case id
        case object
        case ownedBy = "owned_by"
        case displayName = "display_name"
    }
}

public struct GatewayModelPrepareRequest: Codable, Equatable, Sendable {
    public let model: String

    public init(model: String) {
        self.model = model
    }
}

public struct GatewayModelPrepareResponse: Codable, Equatable, Sendable {
    public let ok: Bool
    public let provider: String
    public let model: String
    public let status: String
    public let loaded: Bool
    public let detail: String

    public init(
        ok: Bool,
        provider: String,
        model: String,
        status: String,
        loaded: Bool,
        detail: String
    ) {
        self.ok = ok
        self.provider = provider
        self.model = model
        self.status = status
        self.loaded = loaded
        self.detail = detail
    }
}

public struct GatewayChatCompletionRequest: Codable, Equatable, Sendable {
    public let model: String
    public let messages: [GatewayChatMessage]
    public let stream: Bool?
    public let streamOptions: GatewayStreamOptions?
    public let temperature: Double?
    public let topP: Double?
    public let maxTokens: Int?

    public init(
        model: String,
        messages: [GatewayChatMessage],
        stream: Bool? = nil,
        streamOptions: GatewayStreamOptions? = nil,
        temperature: Double? = nil,
        topP: Double? = nil,
        maxTokens: Int? = nil
    ) {
        self.model = model
        self.messages = messages
        self.stream = stream
        self.streamOptions = streamOptions
        self.temperature = temperature
        self.topP = topP
        self.maxTokens = maxTokens
    }

    public enum CodingKeys: String, CodingKey {
        case model
        case messages
        case stream
        case streamOptions = "stream_options"
        case temperature
        case topP = "top_p"
        case maxTokens = "max_tokens"
    }
}

public struct GatewayChatMessage: Codable, Equatable, Sendable {
    public let role: String
    public let content: String

    public init(role: String, content: String) {
        self.role = role
        self.content = content
    }
}

public struct GatewayStreamOptions: Codable, Equatable, Sendable {
    public let includeUsage: Bool

    public init(includeUsage: Bool) {
        self.includeUsage = includeUsage
    }

    public enum CodingKeys: String, CodingKey {
        case includeUsage = "include_usage"
    }
}

public struct GatewayChatDelta: Codable, Equatable, Sendable {
    public let role: String?
    public let content: String?

    public init(content: String? = nil, role: String? = nil) {
        self.role = role
        self.content = content
    }
}

public struct GatewayChatCompletionChunk: Codable, Equatable, Sendable {
    public struct Choice: Codable, Equatable, Sendable {
        public typealias Delta = GatewayChatDelta

        public let index: Int?
        public let delta: GatewayChatDelta?

        public init(delta: GatewayChatDelta? = nil, index: Int? = nil) {
            self.index = index
            self.delta = delta
        }
    }

    public let choices: [Choice]?
    public let usage: GatewayChatUsage?

    public init(choices: [Choice]? = nil, usage: GatewayChatUsage? = nil) {
        self.choices = choices
        self.usage = usage
    }

    public enum CodingKeys: String, CodingKey {
        case choices
        case usage
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.choices = try container.decodeIfPresent([Choice].self, forKey: .choices)
        // 容错解码 usage：即使非标上游网关返回了非对象或异常类型的 usage，也绝不连带丢弃同帧 choices 正文。
        self.usage = (try? container.decodeIfPresent(GatewayChatUsage.self, forKey: .usage)) ?? nil
    }

    /// 严格提取主候选（`index == 0` 或省略 `index`）的增量文本，绝不拼接或回退放行 `index > 0` 的次候选帧。
    public var primaryDeltaContent: String {
        choices?.first(where: { ($0.index ?? 0) == 0 })?.delta?.content ?? ""
    }
}

public struct GatewayChatUsage: Codable, Equatable, Sendable {
    public let promptTokens: Int
    public let completionTokens: Int
    public let totalTokens: Int

    public init(promptTokens: Int = 0, completionTokens: Int = 0, totalTokens: Int? = nil) {
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.totalTokens = totalTokens ?? Self.saturatingNonNegativeSum(promptTokens, completionTokens)
    }

    public enum CodingKeys: String, CodingKey {
        case promptTokens = "prompt_tokens"
        case completionTokens = "completion_tokens"
        case totalTokens = "total_tokens"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let prompt = Self.decodeLenientTokenCount(from: container, forKey: .promptTokens) ?? 0
        let completion = Self.decodeLenientTokenCount(from: container, forKey: .completionTokens) ?? 0
        let total = Self.decodeLenientTokenCount(from: container, forKey: .totalTokens)
            ?? Self.saturatingNonNegativeSum(prompt, completion)
        self.promptTokens = prompt
        self.completionTokens = completion
        self.totalTokens = total
    }

    private static func saturatingNonNegativeSum(_ lhs: Int, _ rhs: Int) -> Int {
        let clampedLHS = max(0, lhs)
        let clampedRHS = max(0, rhs)
        let (sum, overflow) = clampedLHS.addingReportingOverflow(clampedRHS)
        return overflow ? Int.max : sum
    }

    private static func decodeLenientTokenCount(
        from container: KeyedDecodingContainer<CodingKeys>,
        forKey key: CodingKeys
    ) -> Int? {
        if let intValue = try? container.decodeIfPresent(Int.self, forKey: key) {
            return max(0, intValue)
        }
        if let doubleValue = try? container.decodeIfPresent(Double.self, forKey: key),
           doubleValue.isFinite,
           doubleValue >= 0,
           let exactValue = Int(exactly: doubleValue.rounded()) {
            return max(0, exactValue)
        }
        return nil
    }
}
