import XCTest
@testable import SubKoCore

/// 정해 둔 답을 돌려주는 가짜 다듬기 엔진. 지정한 호출에서 거절하거나 실패하게 할 수 있다.
final class FakeReviser: ContextReviser, @unchecked Sendable {
    var identifier = "fake-reviser"
    var displayName = "가짜 다듬기"
    var guide = "이름은 미짱으로 통일"
    var guideCalls = 0
    var requests: [RevisionRequest] = []
    var replies: [Int: Revision] = [:]
    var extra: [Revision] = []
    var refuseOnCall: Int?
    var failOnCall: Int?

    func prepare() async throws {}

    func makeGuide(sentences: [Sentence], options: TranslationOptions) async throws -> String {
        guideCalls += 1
        return guide
    }

    func revise(_ request: RevisionRequest) async throws -> [Revision] {
        requests.append(request)
        if refuseOnCall == requests.count { throw ContextRevisionRefused() }
        if failOnCall == requests.count { throw SubKoError.revisionFailure("의도한 실패") }
        return request.targetIDs.compactMap { replies[$0] } + extra
    }
}

final class ContextRevisionTests: XCTestCase {
    private func sentences(_ count: Int) -> [Sentence] {
        (0..<count).map { Sentence(id: $0, start: Double($0), end: Double($0) + 1, source: "原文\($0)", translation: "번역\($0)") }
    }

    private func fix(_ id: Int, _ text: String, _ reason: String = "이름 표기 통일") -> Revision {
        Revision(id: id, action: .fix, translation: text, reason: reason)
    }

    // MARK: 예전에 저장한 자료

    func testOldSavedDataStillLoads() throws {
        let sentence = try JSONDecoder().decode(Sentence.self, from: Data("""
        {"id":1,"start":0,"end":1,"source":"原文","words":[],"translation":"번역","flags":["lowConfidence"],"edited":false}
        """.utf8))
        XCTAssertNil(sentence.previousTranslation)
        XCTAssertFalse(sentence.isRevised)

        let state = try JSONDecoder().decode(JobState.self, from: Data("""
        {"fingerprint":"abc","sourcePath":"/a.mkv","duration":10,"recognitionKey":"k","chunks":[],"recognitionComplete":true,"translationKey":"t","updatedAt":0}
        """.utf8))
        XCTAssertNil(state.revisionKey)
        XCTAssertTrue(state.recognitionComplete)

        var legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(JobOptions())) as! [String: Any]
        legacy.removeValue(forKey: "revise")
        let options = try JSONDecoder().decode(JobOptions.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertFalse(options.revisesContext)
    }

    // MARK: 구간 나누기와 적용

    func testRunnerReviewsInSectionsWithWholeFileAndGuide() async throws {
        let reviser = FakeReviser()
        var runner = RevisionRunner(reviser: reviser, options: TranslationOptions())
        runner.sectionSize = 2
        let progress = ProgressBox()
        _ = try await runner.run(sentences(5)) { _, fraction in progress.add(fraction) }

        XCTAssertEqual(reviser.guideCalls, 1)
        XCTAssertEqual(reviser.requests.map(\.targetIDs), [[0, 1], [2, 3], [4]])
        XCTAssertTrue(reviser.requests.allSatisfy { $0.sentences.count == 5 }, "구간마다 영상 전체를 참고 자료로 준다")
        XCTAssertTrue(reviser.requests.allSatisfy { $0.guide == "이름은 미짱으로 통일" })
        XCTAssertEqual(progress.values.count, 3)
        XCTAssertEqual(progress.values.last, 1)
    }

    func testRunnerShowsEverySectionTheSameReferenceEvenAfterEarlierFixes() async throws {
        let reviser = FakeReviser()
        reviser.replies = [0: fix(0, "고친 번역")]
        var runner = RevisionRunner(reviser: reviser, options: TranslationOptions())
        runner.sectionSize = 2
        _ = try await runner.run(sentences(4))
        XCTAssertEqual(reviser.requests[1].sentences[0].translation, "번역0", "참고 자료가 바뀌면 프롬프트 캐시가 깨진다")
    }

    func testRunnerAppliesFixAndRemembersPreviousTranslation() async throws {
        let reviser = FakeReviser()
        reviser.replies = [1: fix(1, " 저기, 미짱 ", "이름 표기 통일")]
        let (result, summary) = try await RevisionRunner(reviser: reviser, options: TranslationOptions()).run(sentences(3))

        XCTAssertEqual(result.map(\.translation), ["번역0", "저기, 미짱", "번역2"])
        XCTAssertEqual(result[1].previousTranslation, "번역1")
        XCTAssertEqual(result[1].revisionNote, "이름 표기 통일")
        XCTAssertTrue(result[1].isRevised)
        XCTAssertFalse(result[1].edited)
        XCTAssertEqual(summary, RevisionSummary(revised: 1, flagged: 0, skippedSections: 0, failure: nil))
    }

    func testRunnerFlagsSuspectSourceWithoutChangingTranslation() async throws {
        let reviser = FakeReviser()
        reviser.replies = [2: Revision(id: 2, action: .flag, translation: "", reason: "받아쓴 말이 앞뒤와 맞지 않음")]
        let (result, summary) = try await RevisionRunner(reviser: reviser, options: TranslationOptions()).run(sentences(3))

        XCTAssertEqual(result[2].translation, "번역2")
        XCTAssertTrue(result[2].flags.contains(.contextMismatch))
        XCTAssertEqual(result[2].revisionNote, "받아쓴 말이 앞뒤와 맞지 않음")
        XCTAssertFalse(result[2].isRevised)
        XCTAssertEqual(summary.flagged, 1)
    }

    func testRunnerLeavesHandEditedAndUntranslatedSentencesAlone() async throws {
        var input = sentences(4)
        input[1].edited = true
        input[2].translation = ""
        let reviser = FakeReviser()
        reviser.extra = [fix(1, "덮어쓰면 안 됨"), fix(2, "빈 줄에 넣으면 안 됨")]
        let (result, _) = try await RevisionRunner(reviser: reviser, options: TranslationOptions()).run(input)

        XCTAssertEqual(reviser.requests[0].targetIDs, [0, 3])
        XCTAssertEqual(result[1].translation, "번역1")
        XCTAssertEqual(result[2].translation, "")
    }

    func testRunnerDiscardsUnusableReplies() async throws {
        let reviser = FakeReviser()
        reviser.replies = [
            0: fix(0, "   "),
            1: fix(1, "번역1"),
            2: fix(2, String(repeating: "아주 긴 문장 ", count: 30)),
            3: fix(3, "깨끗\u{1B}[2J한 번역"),
        ]
        reviser.extra = [fix(99, "없는 번호")]
        let (result, summary) = try await RevisionRunner(reviser: reviser, options: TranslationOptions()).run(sentences(4))

        XCTAssertEqual(result.map(\.translation), ["번역0", "번역1", "번역2", "깨끗[2J한 번역"])
        XCTAssertEqual(summary.revised, 1)
        XCTAssertFalse(result[1].isRevised, "같은 글로 바꾼 것은 고친 것으로 치지 않는다")
    }

    func testRunnerSkipsRefusedSectionAndKeepsGoing() async throws {
        let reviser = FakeReviser()
        reviser.refuseOnCall = 1
        reviser.replies = [0: fix(0, "거절된 구간"), 2: fix(2, "다음 구간")]
        var runner = RevisionRunner(reviser: reviser, options: TranslationOptions())
        runner.sectionSize = 2
        let (result, summary) = try await runner.run(sentences(4))

        XCTAssertEqual(result.map(\.translation), ["번역0", "번역1", "다음 구간", "번역3"])
        XCTAssertEqual(summary.skippedSections, 1)
        XCTAssertEqual(summary.revised, 1)
    }

    func testRunningAgainKeepsTheOriginalTranslationForUndo() async throws {
        let first = FakeReviser()
        first.replies = [0: fix(0, "첫 번째 수정")]
        let (once, _) = try await RevisionRunner(reviser: first, options: TranslationOptions()).run(sentences(2))
        let second = FakeReviser()
        second.replies = [0: fix(0, "두 번째 수정")]
        let (twice, _) = try await RevisionRunner(reviser: second, options: TranslationOptions()).run(once)

        XCTAssertEqual(twice[0].translation, "두 번째 수정")
        XCTAssertEqual(twice[0].previousTranslation, "번역0")
    }

    func testRunningAgainClearsStaleFlag() async throws {
        var input = sentences(2)
        input[1].flags = [.contextMismatch, .lowConfidence]
        input[1].revisionNote = "예전 표시"
        let (result, summary) = try await RevisionRunner(reviser: FakeReviser(), options: TranslationOptions()).run(input)

        XCTAssertEqual(result[1].flags, [.lowConfidence])
        XCTAssertNil(result[1].revisionNote)
        XCTAssertEqual(summary.flagged, 0)
    }

    func testRevertRestoresPreviousTranslation() async throws {
        let reviser = FakeReviser()
        reviser.replies = [0: fix(0, "고친 번역")]
        var (result, _) = try await RevisionRunner(reviser: reviser, options: TranslationOptions()).run(sentences(1))
        result[0].revertRevision()

        XCTAssertEqual(result[0].translation, "번역0")
        XCTAssertNil(result[0].previousTranslation)
        XCTAssertNil(result[0].revisionNote)
    }

    func testRetranslatingClearsRevisionMarks() async throws {
        var input = sentences(1)
        input[0].previousTranslation = "예전 번역"
        input[0].revisionNote = "이름 표기 통일"
        input[0].flags = [.contextMismatch]
        let translator = FakeTranslator()
        let result = try await TranslationRunner(translator: translator, options: TranslationOptions()).run(input, only: [0])

        XCTAssertNil(result[0].previousTranslation)
        XCTAssertNil(result[0].revisionNote)
        XCTAssertFalse(result[0].flags.contains(.contextMismatch))
    }
}

final class ProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Double] = []
    func add(_ value: Double) { lock.lock(); stored.append(value); lock.unlock() }
    var values: [Double] { lock.lock(); defer { lock.unlock() }; return stored }
}

// MARK: Claude API 호출

final class ClaudeReviserTests: XCTestCase {
    private func makeReviser(model: String = ClaudeTranslator.defaultModel) -> ClaudeReviser {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        var reviser = ClaudeReviser(apiKey: "test-key", model: model, session: URLSession(configuration: configuration))
        reviser.retryDelay = 0
        return reviser
    }

    private let all = [
        Sentence(id: 0, start: 0, end: 1, source: "ねえ、みーちゃん", translation: "저기, 미짱"),
        Sentence(id: 1, start: 2, end: 3, source: "みーちゃん、ごめん", translation: "린짱, 미안"),
        Sentence(id: 2, start: 4, end: 5, source: "キムチ", translation: "김치"),
    ]

    private func reply(_ json: String, stop: String = "end_turn") -> String {
        let text = String(decoding: try! JSONEncoder().encode(json), as: UTF8.self)
        return #"{"content":[{"type":"text","text":\#(text)}],"stop_reason":"\#(stop)"}"#
    }

    private func body(_ index: Int) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: StubProtocol.bodies[index]) as? [String: Any])
    }

    func testReviseSendsWholeFileAsCachedReferenceAndReadsRevisions() async throws {
        StubProtocol.reset([(200, reply(#"{"revisions":[{"id":1,"action":"fix","ko":"미짱, 미안","reason":"이름 표기 통일"},{"id":2,"action":"flag","ko":"","reason":"앞뒤와 맞지 않음"}]}"#))])
        let request = RevisionRequest(sentences: all, targetIDs: [1, 2], guide: "みーちゃん=미짱", options: TranslationOptions())
        let revisions = try await makeReviser().revise(request)

        XCTAssertEqual(revisions, [
            Revision(id: 1, action: .fix, translation: "미짱, 미안", reason: "이름 표기 통일"),
            Revision(id: 2, action: .flag, translation: "", reason: "앞뒤와 맞지 않음"),
        ])
        let sent = try XCTUnwrap(StubProtocol.requests.first)
        XCTAssertEqual(sent.value(forHTTPHeaderField: "x-api-key"), "test-key")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "anthropic-version"), "2026-10-21")

        let body = try body(0)
        XCTAssertEqual(body["model"] as? String, "claude-sonnet-5-5")
        let system = try XCTUnwrap(body["system"] as? [[String: Any]])
        XCTAssertEqual(system.count, 1)
        XCTAssertFalse(try XCTUnwrap(system[0]["text"] as? String).contains("みーちゃん"), "영상에서 온 글은 지시문에 섞지 않는다")
        let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        let user = try XCTUnwrap(messages.first?["content"] as? [[String: Any]])
        XCTAssertEqual(user.count, 2)
        let reference = try XCTUnwrap(user[0]["text"] as? String)
        XCTAssertTrue(reference.contains("ねえ、みーちゃん"))
        XCTAssertTrue(reference.contains("린짱, 미안"))
        XCTAssertNotNil(user[0]["cache_control"], "참고 자료까지 캐시해야 구간마다 다시 계산하지 않는다")
        let task = try XCTUnwrap(user[1]["text"] as? String)
        XCTAssertNil(user[1]["cache_control"])
        XCTAssertTrue(task.contains("[1,2]"))
        XCTAssertTrue(task.contains("みーちゃん=미짱"))
        XCTAssertFalse(task.contains("ねえ、みーちゃん"), "구간 요청에는 대사를 다시 싣지 않는다")
        XCTAssertNotNil(body["output_config"])
    }

    func testEverySectionSharesTheSameCachedPrefix() async throws {
        let empty = reply(#"{"revisions":[]}"#)
        StubProtocol.reset([(200, reply(#"{"guide":"기준"}"#)), (200, empty), (200, empty)])
        let reviser = makeReviser()
        _ = try await reviser.makeGuide(sentences: all, options: TranslationOptions())
        _ = try await reviser.revise(RevisionRequest(sentences: all, targetIDs: [0], guide: "기준", options: TranslationOptions()))
        _ = try await reviser.revise(RevisionRequest(sentences: all, targetIDs: [1, 2], guide: "기준", options: TranslationOptions()))

        // 지시문과 참고 자료 블록까지가 캐시되는 앞부분이다. 요청마다 글자 하나까지 같아야 한다.
        let prefixes = try (0..<3).map { index -> Data in
            let body = try body(index)
            let user = try XCTUnwrap((body["messages"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])
            return try JSONSerialization.data(withJSONObject: [try XCTUnwrap(body["system"]), user[0]], options: [.sortedKeys])
        }
        XCTAssertEqual(prefixes[0], prefixes[1])
        XCTAssertEqual(prefixes[1], prefixes[2])
    }

    func testMakeGuideReturnsGuideText() async throws {
        StubProtocol.reset([(200, reply(#"{"guide":"みーちゃん=미짱. 해설은 -다 체."}"#))])
        let guide = try await makeReviser().makeGuide(sentences: all, options: TranslationOptions())
        XCTAssertEqual(guide, "みーちゃん=미짱. 해설은 -다 체.")
    }

    func testRefusalIsReportedAsRefusedSoTheRunCanContinue() async {
        StubProtocol.reset([(200, #"{"content":[],"stop_reason":"refusal","stop_details":{"type":"refusal","category":"general_harms"}}"#)])
        do {
            _ = try await makeReviser().revise(RevisionRequest(sentences: all, targetIDs: [0], guide: "", options: TranslationOptions()))
            XCTFail("거절로 알려야 한다")
        } catch {
            XCTAssertTrue(error is ContextRevisionRefused)
        }
    }

    func testInvalidKeyFailsWithActionableMessage() async {
        StubProtocol.reset([(401, #"{"error":{"type":"authentication_error","message":"invalid x-api-key"}}"#)])
        do {
            _ = try await makeReviser().revise(RevisionRequest(sentences: all, targetIDs: [0], guide: "", options: TranslationOptions()))
            XCTFail("실패해야 한다")
        } catch {
            XCTAssertEqual(StubProtocol.requests.count, 1)
            XCTAssertTrue(error.localizedDescription.contains("API 키"))
            XCTAssertFalse(error.localizedDescription.contains("test-key"))
        }
    }

    func testServerErrorsAreRetriedThenReportedAsRevisionFailure() async {
        StubProtocol.reset([(500, "{}"), (500, "{}"), (500, "{}")])
        do {
            _ = try await makeReviser().revise(RevisionRequest(sentences: all, targetIDs: [0], guide: "", options: TranslationOptions()))
            XCTFail("실패해야 한다")
        } catch {
            XCTAssertEqual(StubProtocol.requests.count, 3)
            XCTAssertTrue(error.localizedDescription.contains("문맥 다듬기"))
        }
    }

    func testPrepareRequiresKey() async {
        let reviser = ClaudeReviser(apiKey: "")
        do {
            try await reviser.prepare()
            XCTFail("키가 없으면 실패해야 한다")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("API 키"))
        }
    }
}

final class RevisionSummaryTests: XCTestCase {
    func testMessageDescribesOutcomeInPlainWords() {
        XCTAssertEqual(RevisionSummary(revised: 0, flagged: 0, skippedSections: 0, failure: nil).message, "흐름에 맞지 않는 곳을 찾지 못했습니다.")
        XCTAssertEqual(RevisionSummary(revised: 23, flagged: 0, skippedSections: 0, failure: nil).message, "23곳을 고쳤습니다.")
        XCTAssertEqual(RevisionSummary(revised: 23, flagged: 6, skippedSections: 0, failure: nil).message, "23곳을 고치고 6곳에 확인 표시를 붙였습니다.")
        let partial = RevisionSummary(revised: 2, flagged: 0, skippedSections: 1, failure: "네트워크 연결을 확인하세요.").message
        XCTAssertTrue(partial.contains("거절한 1개 구간"))
        XCTAssertTrue(partial.contains("끝까지 하지 못했습니다. 네트워크 연결을 확인하세요."))
    }

    func testEstimateAddsTimeForRevision() {
        var options = JobOptions()
        let plain = Pipeline.estimatedSeconds(duration: 3600, options: options)
        options.revise = true
        XCTAssertGreaterThan(Pipeline.estimatedSeconds(duration: 3600, options: options), plain)
    }
}
