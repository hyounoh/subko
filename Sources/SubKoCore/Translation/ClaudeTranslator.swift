import Foundation

/// Claude API를 쓰는 번역 제공자. 자막 텍스트만 전송하며 영상·음성은 보내지 않는다.
/// Swift용 공식 SDK가 없어 Messages API를 HTTP로 직접 호출한다.
public struct ClaudeTranslator: Translator {
    /// 자막 번역은 문장이 짧고 문맥·용어집을 함께 주므로 Sonnet을 기본으로 한다. Opus의 절반 비용이다.
    public static let defaultModel = "claude-sonnet-5-5"
    public static let selectableModels = ["claude-sonnet-5-5", "claude-opus-5-5", "claude-haiku-5-5"]

    public var model: String { client.model }
    private var client: ClaudeClient
    /// 다시 시도하기 전에 기다리는 기본 시간(초). 시도할 때마다 배로 늘린다.
    var retryDelay: Double {
        get { client.retryDelay }
        set { client.retryDelay = newValue }
    }

    public var identifier: String { "claude:\(model)" }
    public var displayName: String { "Claude API (\(model))" }
    public var sendsTextOffDevice: Bool { true }
    public var followsInstructions: Bool { true }
    public var preferredBatchSize: Int { 40 }

    public init(
        apiKey: String, model: String = ClaudeTranslator.defaultModel,
        endpoint: URL = URL(string: "https://api.anthropic.com/v1/messages")!, session: URLSession = .shared
    ) {
        client = ClaudeClient(apiKey: apiKey, model: model, endpoint: endpoint, session: session)
    }

    public func prepare() async throws {
        guard !client.apiKey.isEmpty else {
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
        try client.body(
            system: [[
                "type": "text",
                "text": Self.systemPrompt(options: request.options),
                "cache_control": ["type": "ephemeral"],
            ]],
            user: try Self.userContent(for: request),
            schema: Self.outputSchema
        )
    }

    var usesServerFallback: Bool { client.usesServerFallback }

    // MARK: 호출

    private struct Output: Decodable {
        struct Entry: Decodable {
            var id: Int
            var ko: String
        }
        var translations: [Entry]
    }

    public func translate(_ request: TranslationRequest) async throws -> [Int: String] {
        do {
            return try Self.decode(try await client.send(try requestBody(for: request)))
        } catch let failure as ClaudeClient.Failure {
            throw Self.error(for: failure)
        }
    }

    static func parse(_ data: Data, expected: Int) throws -> [Int: String] {
        do {
            return try decode(try ClaudeClient.text(in: data))
        } catch let failure as ClaudeClient.Failure {
            throw error(for: failure)
        }
    }

    private static func decode(_ text: String) throws -> [Int: String] {
        guard let output = try? JSONDecoder().decode(Output.self, from: Data(text.utf8)) else {
            throw ClaudeClient.Failure.unreadable
        }
        return Dictionary(output.translations.map { ($0.id, $0.ko) }, uniquingKeysWith: { _, new in new })
    }

    private static func error(for failure: ClaudeClient.Failure) -> SubKoError {
        switch failure {
        case .badKey:
            return .translatorUnavailable("Claude API 키가 올바르지 않거나 권한이 없습니다. 설정에서 키를 확인하세요.")
        case .network(let detail):
            return .translationFailure("네트워크 연결을 확인하세요. (\(detail))")
        case .busy(let message):
            return .translationFailure("Claude API가 잠시 요청을 받지 못했습니다. (\(message))")
        case .rejected(let message):
            return .translationFailure("Claude API 오류: \(message)")
        case .refused(let category):
            return .translationFailure("Claude가 이 구간의 번역을 거절했습니다(\(category ?? "사유 미상")). 기기 내 번역으로 바꿔 다시 시도할 수 있습니다.")
        case .truncated:
            return .translationFailure("번역 결과가 너무 길어 잘렸습니다.")
        case .unreadable:
            return .translationFailure("Claude의 응답을 읽지 못했습니다.")
        }
    }
}
