import XCTest
@testable import SubKoCore

/// 요청을 기록하고 정해진 규칙으로 답하는 가짜 번역기.
final class FakeTranslator: Translator, @unchecked Sendable {
    var identifier = "fake"
    var displayName = "가짜 번역기"
    var sendsTextOffDevice = false
    var followsInstructions: Bool
    var preferredBatchSize: Int
    var requests: [TranslationRequest] = []
    var skipIDs: Set<Int> = []
    var reply: (String) -> String = { "번역(\($0))" }
    var failOnCall: Int?

    init(followsInstructions: Bool = true, batchSize: Int = 2) {
        self.followsInstructions = followsInstructions
        self.preferredBatchSize = batchSize
    }

    func prepare() async throws {}

    func translate(_ request: TranslationRequest) async throws -> [Int: String] {
        requests.append(request)
        if let failOnCall, requests.count == failOnCall {
            throw SubKoError.translationFailure("의도한 실패")
        }
        var output: [Int: String] = [:]
        for item in request.items where !skipIDs.contains(item.id) {
            output[item.id] = reply(item.text)
        }
        skipIDs = []
        return output
    }
}

final class TranslationTests: XCTestCase {
    private func sentences(_ sources: [String]) -> [Sentence] {
        sources.enumerated().map { Sentence(id: $0, start: Double($0), end: Double($0) + 1, source: $1) }
    }

    func testGlossaryParsesSeveralSeparators() {
        let glossary = Glossary(text: "# 주석\n田中=다나카\n鈴木 → 스즈키\n東京\t도쿄\n\n잘못된줄\n佐藤,사토")
        XCTAssertEqual(glossary.entries.map(\.source), ["田中", "鈴木", "東京", "佐藤"])
        XCTAssertEqual(glossary.entries.map(\.target), ["다나카", "스즈키", "도쿄", "사토"])
        XCTAssertEqual(Glossary(text: glossary.text), glossary)
    }

    func testGlossarySubstitutesLongestFirst() {
        let glossary = Glossary(text: "田中=다나카\n田中太郎=다나카 타로")
        XCTAssertEqual(glossary.substitute(in: "田中太郎と田中"), "다나카 타로と다나카")
    }

    func testRunnerBatchesAndPassesContext() async throws {
        let translator = FakeTranslator(batchSize: 2)
        let runner = TranslationRunner(translator: translator, options: TranslationOptions())
        let result = try await runner.run(sentences(["一", "二", "三", "四", "五"]))
        XCTAssertEqual(result.map(\.translation), ["번역(一)", "번역(二)", "번역(三)", "번역(四)", "번역(五)"])
        XCTAssertEqual(translator.requests.map { $0.items.map(\.id) }, [[0, 1], [2, 3], [4]])
        XCTAssertTrue(translator.requests[0].context.isEmpty)
        XCTAssertEqual(translator.requests[2].context.map(\.source), ["二", "三", "四"])
        XCTAssertEqual(translator.requests[2].context.map(\.translation), ["번역(二)", "번역(三)", "번역(四)"])
    }

    func testRunnerSkipsTranslatedAndEditedSentences() async throws {
        let translator = FakeTranslator(batchSize: 10)
        var input = sentences(["一", "二", "三"])
        input[0].translation = "이미 번역됨"
        input[1].translation = "사람이 고침"
        input[1].edited = true
        let result = try await TranslationRunner(translator: translator, options: TranslationOptions()).run(input)
        XCTAssertEqual(result.map(\.translation), ["이미 번역됨", "사람이 고침", "번역(三)"])
        XCTAssertEqual(translator.requests.flatMap { $0.items.map(\.id) }, [2])
    }

    func testRunnerRetranslatesOnlyRequestedRange() async throws {
        let translator = FakeTranslator(batchSize: 10)
        var input = sentences(["一", "二", "三"])
        for index in input.indices { input[index].translation = "이전" }
        input[1].edited = true
        let result = try await TranslationRunner(translator: translator, options: TranslationOptions()).run(input, only: [1])
        XCTAssertEqual(result.map(\.translation), ["이전", "번역(二)", "이전"])
        XCTAssertFalse(result[1].edited)
    }

    func testRunnerRetriesMissingItemsOnce() async throws {
        let translator = FakeTranslator(batchSize: 10)
        translator.skipIDs = [1]
        let result = try await TranslationRunner(translator: translator, options: TranslationOptions()).run(sentences(["一", "二", "三"]))
        XCTAssertEqual(result[1].translation, "번역(二)")
        XCTAssertEqual(translator.requests.count, 2)
        XCTAssertEqual(translator.requests[1].items.map(\.id), [1])
    }

    func testRunnerReportsProgressAfterEachBatch() async throws {
        let translator = FakeTranslator(batchSize: 2)
        let recorder = Recorder()
        _ = try await TranslationRunner(translator: translator, options: TranslationOptions()).run(sentences(["一", "二", "三"])) { current, fraction in
            await recorder.add(fraction, translated: current.filter { !$0.translation.isEmpty }.count)
        }
        let entries = await recorder.entries
        XCTAssertEqual(entries.map(\.0), [2.0 / 3.0, 1.0])
        XCTAssertEqual(entries.map(\.1), [2, 3])
    }

    actor Recorder {
        var entries: [(Double, Int)] = []
        func add(_ fraction: Double, translated: Int) { entries.append((fraction, translated)) }
    }

    func testPlainTranslatorGetsGlossarySubstitutedSource() async throws {
        let translator = FakeTranslator(followsInstructions: false)
        translator.reply = { $0 }
        let options = TranslationOptions(glossary: Glossary(text: "田中=다나카"))
        let result = try await TranslationRunner(translator: translator, options: options).run(sentences(["田中さん"]))
        XCTAssertEqual(translator.requests[0].items[0].text, "다나카さん")
        XCTAssertFalse(result[0].flags.contains(.glossaryMissed))
    }

    func testFlagsGlossaryMissNumberMismatchEmptyAndCulturalExpression() async throws {
        let options = TranslationOptions(glossary: Glossary(text: "田中=다나카"))
        let smart = FakeTranslator(batchSize: 10)
        smart.reply = { text in
            switch text {
            case "田中さん": return "타나카 씨"
            case "2024年に15人": return "2024년에 열다섯 명"
            case "空": return ""
            default: return "괜찮음"
            }
        }
        var input = sentences(["田中さん", "2024年に15人", "空", "ドキドキする", "3人"])
        input[4].flags = [.lowConfidence]
        let result = try await TranslationRunner(translator: smart, options: options).run(input)
        XCTAssertEqual(result[0].flags, [.glossaryMissed])
        XCTAssertEqual(result[1].flags, [.numberMismatch])
        XCTAssertEqual(result[2].flags, [.empty])
        XCTAssertEqual(result[3].flags, [], "지시를 따르는 번역기에는 표현 확인 표시를 붙이지 않는다")
        XCTAssertEqual(result[4].flags, [.lowConfidence], "한 자리 숫자는 풀어 쓸 수 있으므로 검사하지 않고, 인식 단계 표시는 유지한다")

        let plain = FakeTranslator(followsInstructions: false, batchSize: 10)
        let plainResult = try await TranslationRunner(translator: plain, options: TranslationOptions()).run(sentences(["ドキドキする", "行きます"]))
        XCTAssertEqual(plainResult[0].flags, [.culturalExpression])
        XCTAssertEqual(plainResult[1].flags, [])
    }

    func testNumbersPreservedHandlesFullwidthAndCommas() {
        XCTAssertTrue(TranslationChecks.numbersPreserved(source: "１０００円", translation: "1,000엔"))
        XCTAssertFalse(TranslationChecks.numbersPreserved(source: "1000円", translation: "100엔"))
        XCTAssertTrue(TranslationChecks.numbersPreserved(source: "数字なし", translation: "숫자 없음"))
    }

    func testOptionsCacheKeyChangesWithOptions() {
        var options = TranslationOptions()
        let base = options.cacheKey
        XCTAssertEqual(base, TranslationOptions().cacheKey)
        options.tone = .banmal
        XCTAssertNotEqual(base, options.cacheKey)
    }

    // MARK: Claude 요청 형식

    func testClaudeRequestBodyShape() throws {
        let translator = ClaudeTranslator(apiKey: "test-key")
        let options = TranslationOptions(tone: .haeyo, glossary: Glossary(text: "田中=다나카"), styleNotes: "하루카는 반말")
        let request = TranslationRequest(
            items: [.init(id: 7, text: "行こう")], context: [(source: "準備できた？", translation: "준비됐어?")], options: options
        )
        let body = try JSONSerialization.jsonObject(with: translator.requestBody(for: request)) as! [String: Any]
        XCTAssertEqual(body["model"] as? String, "claude-sonnet-5-5")
        XCTAssertEqual(body["fallbacks"] as? String, "default")
        XCTAssertNil(body["thinking"], "thinking 설정은 보내지 않는다(모델 기본값을 쓴다)")
        XCTAssertNil(body["temperature"])
        let system = (body["system"] as! [[String: Any]])[0]
        let prompt = system["text"] as! String
        XCTAssertTrue(prompt.contains("田中 → 다나카"))
        XCTAssertTrue(prompt.contains("해요체로 통일"))
        XCTAssertTrue(prompt.contains("하루카는 반말"))
        XCTAssertEqual((system["cache_control"] as! [String: String])["type"], "ephemeral")
        let format = (body["output_config"] as! [String: Any])["format"] as! [String: Any]
        XCTAssertEqual(format["type"] as? String, "json_schema")
        let user = (body["messages"] as! [[String: Any]])[0]["content"] as! String
        let payload = try JSONSerialization.jsonObject(with: Data(user.utf8)) as! [String: Any]
        XCTAssertEqual((payload["items"] as! [[String: Any]])[0]["id"] as? Int, 7)
        XCTAssertEqual((payload["context"] as! [[String: String]])[0]["ko"], "준비됐어?")
    }

    func testClaudeSystemPromptIsStableAcrossBatches() {
        let options = TranslationOptions()
        XCTAssertEqual(ClaudeTranslator.systemPrompt(options: options), ClaudeTranslator.systemPrompt(options: options))
    }

    func testClaudeHaikuDoesNotSendFallbacks() throws {
        let translator = ClaudeTranslator(apiKey: "k", model: "claude-haiku-5-5")
        let request = TranslationRequest(items: [.init(id: 0, text: "あ")], options: TranslationOptions())
        let body = try JSONSerialization.jsonObject(with: translator.requestBody(for: request)) as! [String: Any]
        XCTAssertNil(body["fallbacks"])
    }

    func testClaudeParsesStructuredOutput() throws {
        let response = #"{"content":[{"type":"thinking","thinking":""},{"type":"text","text":"{\"translations\":[{\"id\":3,\"ko\":\"가자\"},{\"id\":4,\"ko\":\"응\"}]}"}],"stop_reason":"end_turn"}"#
        XCTAssertEqual(try ClaudeTranslator.parse(Data(response.utf8), expected: 2), [3: "가자", 4: "응"])
    }

    func testClaudeParseSurfacesRefusalAndTruncation() {
        let refusal = #"{"content":[],"stop_reason":"refusal","stop_details":{"type":"refusal","category":"cyber"}}"#
        XCTAssertThrowsError(try ClaudeTranslator.parse(Data(refusal.utf8), expected: 1)) { error in
            XCTAssertTrue(error.localizedDescription.contains("거절"))
        }
        let truncated = #"{"content":[{"type":"text","text":"{\"translations\":[{\"id\":1"}],"stop_reason":"max_tokens"}"#
        XCTAssertThrowsError(try ClaudeTranslator.parse(Data(truncated.utf8), expected: 1))
        let garbage = #"{"content":[{"type":"text","text":"not json"}],"stop_reason":"end_turn"}"#
        XCTAssertThrowsError(try ClaudeTranslator.parse(Data(garbage.utf8), expected: 1))
    }

    func testClaudePrepareRequiresKey() async {
        do {
            try await ClaudeTranslator(apiKey: "").prepare()
            XCTFail("키가 없으면 실패해야 한다")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("API 키"))
        }
    }
}
