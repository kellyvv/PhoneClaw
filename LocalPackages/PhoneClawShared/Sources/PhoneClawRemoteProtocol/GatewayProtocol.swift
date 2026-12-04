import Foundation

// MARK: - 极简 HTTP 请求解析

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

    /// 从累积缓冲区解析 HTTP 请求；请求头或请求体未收齐时返回 nil 以便继续接收。
    public static func parse(_ buffer: Data) -> GatewayHTTPRequest? {
        let sep = Data("\r\n\r\n".utf8)
        guard let headerEnd = buffer.range(of: sep) else { return nil }
        let headerData = buffer.subdata(in: buffer.startIndex..<headerEnd.lowerBound)
        guard let headerText = String(data: headerData, encoding: .utf8) else { return nil }

        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[k] = v
        }

        let bodyStart = headerEnd.upperBound
        let contentLength = headers["content-length"].flatMap { Int($0) } ?? 0
        let available = buffer.distance(from: bodyStart, to: buffer.endIndex)
        guard available >= contentLength else { return nil }
        let body = contentLength > 0
            ? buffer.subdata(in: bodyStart..<buffer.index(bodyStart, offsetBy: contentLength))
            : Data()
        return GatewayHTTPRequest(
            method: String(parts[0]),
            path: String(parts[1]),
            headers: headers,
            body: body
        )
    }
}

// MARK: - 配对来源策略与设备模型

public enum PairOriginPolicy: Sendable {
    public static func allows(origin: String?, referer: String?) -> Bool {
        isAllowedLoopbackOrigin(origin) && isAllowedLoopbackOrigin(referer)
    }

    public static func isAllowedLoopbackOrigin(_ value: String?) -> Bool {
        guard let value, !value.isEmpty else { return true }
        guard let url = URL(string: value),
              let host = url.host?.lowercased() else {
            return false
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

public struct GatewayChatCompletionChunk: Codable, Equatable, Sendable {
    public struct Choice: Codable, Equatable, Sendable {
        public struct Delta: Codable, Equatable, Sendable {
            public let content: String?

            public init(content: String? = nil) {
                self.content = content
            }
        }

        public let delta: Delta

        public init(delta: Delta) {
            self.delta = delta
        }
    }

    public let choices: [Choice]?
    public let usage: GatewayChatUsage?

    public init(choices: [Choice]? = nil, usage: GatewayChatUsage? = nil) {
        self.choices = choices
        self.usage = usage
    }
}

public struct GatewayChatUsage: Codable, Equatable, Sendable {
    public let promptTokens: Int
    public let completionTokens: Int

    public init(promptTokens: Int, completionTokens: Int) {
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
    }

    public enum CodingKeys: String, CodingKey {
        case promptTokens = "prompt_tokens"
        case completionTokens = "completion_tokens"
    }
}
