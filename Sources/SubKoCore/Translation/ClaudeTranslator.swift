import Foundation

/// Claude API를 쓰는 번역 제공자. 자막 텍스트만 전송하며 영상·음성은 보내지 않는다.
/// Swift용 공식 SDK가 없어 Messages API를 HTTP로 직접 호출한다.
public struct ClaudeTranslator: Translator {
    /// 자막 번역은 문장이 짧고 문맥·용어집을 함께 주므로 Sonnet을 기본으로 한다. Opus의 절반 비용이다.
    public static let defaultModel = "claude-sonnet-5-5"
    public static let selectableModels = ["claude-sonnet-5-5", "claude-opus-5-5", "claude-haiku-5-5"]

    public let model: String
    private let apiKey: String
    private let endpoint: URL
    private let session: URLSession
    /// 다시 시도하기 전에 기다리는 기본 시간(초). 시도할 때마다 배로 늘린다.
    var retryDelay: Double = 3

    public var identifier: String { "claude:\(model)" }
    public var displayName: String { "Claude API (\(model))" }
    public var sendsTextOffDevice: Bool { true }
    public var followsInstructions: Bool { true }
    public var preferredBatchSize: Int { 40 }

    public init(
        apiKey: String, model: String = ClaudeTranslator.defaultModel,
        endpoint: URL = URL(string: "https://api.anthropic.com/v1/messages")!, session: URLSession = .shared
    ) {
        self.apiKey = apiKey
        self.model = model
        self.endpoint = endpoint
        self.session = session
    }

    public func prepare() async throws {
        guard !apiKey.isEmpty else {
            throw SubKoError.translatorUnavailable("Claude API 키가 없습니다. 설정에서 키를 입력하세요.")
        }
    }

    // MARK: 프롬프트

    /// 작업 내내 변하지 않는 지시문. 묶음마다 같은 글이 가도록 해서 프롬프트 캐시가 적중하게 한다.
    static func systemPrompt(options: TranslationOptions) -> String {
        var lines = [
            "일본어 영상의 대사를 한국어 자막으로 옮긴다. 결과는 사람이 화면에서 읽는 자막이므로, 한국 사람이 처음부터 한국어로 쓴 것처럼 자연스러워야 한다.",
            "",
            "입력은 JSON이다. `context`는 바로 앞 대사와 그 번역으로, 흐름을 잡는 참고용이며 다시 번역하지 않는다. `items`의 각 대사를 번역해 같은 `id`로 돌려준다. 대사를 합치거나 나누지 말고, 입력한 id마다 번역 하나를 낸다.",
            "",
            "번역 원칙:",
            "- 일본어는 주어와 목적어를 자주 생략한다. 앞뒤 대사를 보고 누가 누구에게 하는 말인지 파악해, 한국어로 어색하지 않을 만큼만 복원한다. 확실하지 않으면 주어 없이 자연스러운 문장으로 둔다.",
            "- 문장 끝 표현(〜だよね, 〜じゃない, 〜かな, 〜けど 등)에 담긴 망설임·확인·동의 구함 같은 뉘앙스를 한국어 어미로 살린다.",
            "- 의성어·의태어, 말장난, 문화 고유 표현은 직역하지 말고 같은 느낌을 주는 한국어 표현으로 바꾼다.",
            "- 숫자·날짜·단위는 한국어 관습대로 쓰되 값은 원문과 같아야 한다. 한자 숫자는 아라비아 숫자로 정리한다.",
            "- 음성 인식으로 만든 원문이라 동음이의어 한자 오류나 잘못 들은 단어가 섞여 있을 수 있다. 문맥상 분명한 오류는 뜻에 맞게 옮긴다.",
            "- 원문에 없는 설명이나 주석을 덧붙이지 않는다. 일본어가 아닌 대사(영어 등)는 뜻을 한국어로 옮긴다.",
            "- 말투: \(options.tone.instruction)",
            "- 호칭: \(options.honorifics.instruction)",
        ]
        if options.concise {
            lines.append("- 자막은 짧은 시간에 읽어야 한다. 뜻과 뉘앙스를 지키는 한에서 군말을 덜고 간결하게 쓴다. 한 대사는 가급적 36자를 넘기지 않는다.")
        }
        if !options.glossary.isEmpty {
            lines.append("")
            lines.append("용어집(왼쪽 표기가 나오면 반드시 오른쪽 표기로 쓴다):")
            lines.append(contentsOf: options.glossary.entries.map { "- \($0.source) → \($0.target)" })
        }
        let hints = options.sourceHints.trimmingCharacters(in: .whitespacesAndNewlines)
        if !hints.isEmpty {
            lines.append("")
            lines.append("이 작품에 나오는 고유명사: \(hints)")
            lines.append("원문에 이와 발음이 같거나 비슷한 다른 표기가 나오면 음성 인식 오류로 보고, 위 고유명사로 이해해 옮긴다.")
        }
        let notes = options.styleNotes.trimmingCharacters(in: .whitespacesAndNewlines)
        if !notes.isEmpty {
            lines.append("")
            lines.append("작품·인물 메모:")
            lines.append(notes)
        }
        return lines.joined(separator: "\n")
    }

    static func userContent(for request: TranslationRequest) throws -> String {
        let payload: [String: Any] = [
            "context": request.context.map { ["ja": $0.source, "ko": $0.translation] },
            "items": request.items.map { ["id": $0.id, "ja": $0.text] as [String: Any] },
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    static let outputSchema: [String: Any] = [
        "type": "object",
        "properties": [
            "translations": [
                "type": "array",
                "items": [
                    "type": "object",
                    "properties": ["id": ["type": "integer"], "ko": ["type": "string"]],
                    "required": ["id", "ko"],
                    "additionalProperties": false,
                ] as [String: Any],
            ] as [String: Any],
        ],
        "required": ["translations"],
        "additionalProperties": false,
    ]

    func requestBody(for request: TranslationRequest) throws -> Data {
        var body: [String: Any] = [:]
        if usesServerFallback {
            // 안전 분류기가 묶음 하나를 거절해도 작업 전체가 멈추지 않도록 서버 측 대체 모델을 켠다.
            body["fallbacks"] = "default"
        }
        body.merge([
            "model": model,
            "max_tokens": 16000,
            "system": [[
                "type": "text",
                "text": Self.systemPrompt(options: request.options),
                "cache_control": ["type": "ephemeral"],
            ] as [String: Any]],
            "messages": [["role": "user", "content": try Self.userContent(for: request)]],
            "output_config": ["format": ["type": "json_schema", "schema": Self.outputSchema] as [String: Any]],
        ]) { _, new in new }
        return try JSONSerialization.data(withJSONObject: body)
    }

    /// 서버 측 대체(fallbacks)는 Opus 5.5와 Sonnet 5.5에서만 쓴다. Haiku 5.5는 지원하지 않는다.
    var usesServerFallback: Bool {
        model.hasPrefix("claude-opus-5-5") || model.hasPrefix("claude-sonnet-5-5")
    }

    // MARK: 호출

    private struct Response: Decodable {
        struct Block: Decodable {
            var type: String
            var text: String?
        }
        struct StopDetails: Decodable {
            var category: String?
        }
        var content: [Block]?
        var stop_reason: String?
        var stop_details: StopDetails?
    }

    private struct APIError: Decodable {
        struct Detail: Decodable {
            var type: String?
            var message: String?
        }
        var error: Detail?
    }

    private struct Output: Decodable {
        struct Entry: Decodable {
            var id: Int
            var ko: String
        }
        var translations: [Entry]
    }

    public func translate(_ request: TranslationRequest) async throws -> [Int: String] {
        var urlRequest = URLRequest(url: endpoint)
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = 600
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        urlRequest.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        if usesServerFallback {
            urlRequest.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta")
        }
        urlRequest.httpBody = try requestBody(for: request)

        var lastError: Error = SubKoError.translationFailure("알 수 없는 오류")
        for attempt in 0..<3 {
            try Task.checkCancellation()
            if attempt > 0 {
                try await Task.sleep(nanoseconds: UInt64(Double(attempt) * retryDelay * 1_000_000_000))
            }
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await session.data(for: urlRequest)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = SubKoError.translationFailure("네트워크 연결을 확인하세요. (\(error.localizedDescription))")
                continue
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else {
                let message = (try? JSONDecoder().decode(APIError.self, from: data))?.error?.message ?? "HTTP \(status)"
                switch status {
                case 401, 403:
                    throw SubKoError.translatorUnavailable("Claude API 키가 올바르지 않거나 권한이 없습니다. 설정에서 키를 확인하세요.")
                case 429, 500...599:
                    lastError = SubKoError.translationFailure("Claude API가 잠시 요청을 받지 못했습니다. (\(message))")
                    continue
                default:
                    throw SubKoError.translationFailure("Claude API 오류: \(message)")
                }
            }
            return try Self.parse(data, expected: request.items.count)
        }
        throw lastError
    }

    static func parse(_ data: Data, expected: Int) throws -> [Int: String] {
        let response = try JSONDecoder().decode(Response.self, from: data)
        switch response.stop_reason {
        case "refusal":
            throw SubKoError.translationFailure("Claude가 이 구간의 번역을 거절했습니다(\(response.stop_details?.category ?? "사유 미상")). 기기 내 번역으로 바꿔 다시 시도할 수 있습니다.")
        case "max_tokens":
            throw SubKoError.translationFailure("번역 결과가 너무 길어 잘렸습니다.")
        default:
            break
        }
        guard let text = response.content?.first(where: { $0.type == "text" })?.text,
              let output = try? JSONDecoder().decode(Output.self, from: Data(text.utf8))
        else {
            throw SubKoError.translationFailure("Claude의 응답을 읽지 못했습니다.")
        }
        return Dictionary(output.translations.map { ($0.id, $0.ko) }, uniquingKeysWith: { _, new in new })
    }
}
