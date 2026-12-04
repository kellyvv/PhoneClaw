import Foundation
import PhoneClawRemoteProtocol
import XCTest
@testable import PhoneClawGateway

final class GatewayBackwardCompatibilityTests: XCTestCase {

    func testAll15LegacyProviderKindRawValuesDecode() throws {
        let rawValues = [
            "codexCLI", "antigravityCLI", "ollama",
            "openai", "openRouter", "deepSeek", "miniMax", "miMo",
            "aiHubMix", "senseAudio", "lmStudio", "liteLLM", "vLLM",
            "openAICompatible", "echo"
        ]

        for raw in rawValues {
            let json = Data("\"\(raw)\"".utf8)
            let decoded = try JSONDecoder().decode(ProviderKind.self, from: json)
            XCTAssertEqual(decoded.rawValue, raw)
        }
    }

    func testLegacyProviderConfigJSONWithMissingFieldsDecodesAndOmitsAPIKeyOnEncode() throws {
        let fixedUUID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let legacyJSON = """
        [
          {
            "name": "legacy-echo",
            "baseURL": "",
            "enabled": false
          },
          {
            "name": "legacy-custom",
            "baseURL": "http://127.0.0.1:8080/v1",
            "enabled": true
          },
          {
            "uuid": "\(fixedUUID.uuidString)",
            "name": "openai-old",
            "baseURL": "https://api.openai.com/v1",
            "kind": "openai",
            "apiKey": "sk-legacy-secret-123",
            "modelsText": "gpt-4o",
            "enabled": true
          }
        ]
        """

        let configs = try JSONDecoder().decode([ProviderConfig].self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(configs.count, 3)

        // 空 baseURL 且无 kind 应回退为 .echo
        XCTAssertEqual(configs[0].kind, .echo)
        XCTAssertEqual(configs[0].apiKey, "")
        XCTAssertEqual(configs[0].modelsText, "")

        // 非空 baseURL 且无 kind 应回退为 .openAICompatible
        XCTAssertEqual(configs[1].kind, .openAICompatible)

        // 含 apiKey 的旧配置能无损解码，但重新编码绝不能把 apiKey 写入 JSON
        XCTAssertEqual(configs[2].uuid, fixedUUID)
        XCTAssertEqual(configs[2].kind, .openai)
        XCTAssertEqual(configs[2].apiKey, "sk-legacy-secret-123")

        let reencoded = try JSONEncoder().encode(configs)
        let reencodedText = String(decoding: reencoded, as: UTF8.self)
        XCTAssertFalse(reencodedText.contains("sk-legacy-secret-123"))
        XCTAssertFalse(reencodedText.contains("\"apiKey\""))
    }

    func testGatewayBodyRewritesModelPreservingParametersAndParsesFragmentedHTTPRequests() throws {
        let originalBody = Data("""
        {
          "model": "ollama/qwen3:8b",
          "messages": [
            {"role": "system", "content": "sys"},
            {"role": "user", "content": "first"},
            {"role": "assistant", "content": "reply"},
            {"role": "user", "content": "latest question"}
          ],
          "stream": true,
          "temperature": 0.4,
          "max_tokens": 512
        }
        """.utf8)

        XCTAssertEqual(GatewayBody.model(originalBody), "ollama/qwen3:8b")
        XCTAssertEqual(GatewayBody.lastUserContent(originalBody), "latest question")

        let rewritten = GatewayBody.rewriteModel(originalBody, to: "qwen3:8b")
        let decoded = try JSONDecoder().decode(GatewayChatCompletionRequest.self, from: rewritten)
        XCTAssertEqual(decoded.model, "qwen3:8b")
        XCTAssertEqual(decoded.stream, true)
        XCTAssertEqual(decoded.temperature, 0.4)
        XCTAssertEqual(decoded.maxTokens, 512)
        XCTAssertEqual(decoded.messages.count, 4)

        // 半包 HTTP 请求应返回 nil，收齐后应完整解析
        let payload = #"{"name":"iPhone"}"#
        let rawHTTP = """
        POST /pair HTTP/1.1\r
        Host: localhost\r
        Content-Length: \(payload.utf8.count)\r
        \r
        \(payload)
        """
        let fullData = Data(rawHTTP.utf8)
        let halfData = fullData.prefix(fullData.count - 4)
        XCTAssertNil(GatewayHTTPRequest.parse(halfData))

        let parsed = try XCTUnwrap(GatewayHTTPRequest.parse(fullData))
        XCTAssertEqual(parsed.method, "POST")
        XCTAssertEqual(parsed.path, "/pair")
        XCTAssertEqual(GatewayBody.deviceName(parsed.body), "iPhone")
    }
}
