import XCTest
@testable import SubKoCore

final class ReviewOperationsTests: XCTestCase {
    var workDirectory: URL!
    var store: JobStore!

    override func setUpWithError() throws {
        try XCTSkipIf((try? MediaTools.locate("ffmpeg")) == nil, "ffmpeg가 없어 건너뜁니다")
        workDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("subko-review-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: true)
        store = JobStore(root: workDirectory.appendingPathComponent("cache"))
    }

    override func tearDownWithError() throws {
        if let workDirectory { try? FileManager.default.removeItem(at: workDirectory) }
    }

    private func makeAudio() throws -> URL {
        let url = workDirectory.appendingPathComponent("tone.wav")
        let result = try MediaTools.run(try MediaTools.locate("ffmpeg"), [
            "-v", "error", "-y", "-f", "lavfi", "-i", "sine=frequency=440:duration=30", url.path,
        ])
        XCTAssertEqual(result.status, 0, result.stderr)
        return url
    }

    private var sentences: [Sentence] {
        [
            Sentence(id: 0, start: 1, end: 3, source: "一", translation: "하나"),
            Sentence(id: 1, start: 10, end: 12, source: "二", translation: "둘"),
            Sentence(id: 2, start: 13, end: 15, source: "三", translation: "셋"),
            Sentence(id: 3, start: 20, end: 22, source: "四", translation: "넷"),
        ]
    }

    func testRetranslateChangesOnlySelectedSentencesAndSaves() async throws {
        let translator = FakeTranslator(batchSize: 10)
        translator.reply = { "새 번역(\($0))" }
        let pipeline = Pipeline(store: store, makeRecognizer: { _ in FakeRecognizer() }, makeTranslator: { _ in translator })
        let result = try await pipeline.retranslate(sentences, ids: [1, 2], options: JobOptions(), fingerprint: "abc")
        XCTAssertEqual(result.map(\.translation), ["하나", "새 번역(二)", "새 번역(三)", "넷"])
        XCTAssertEqual(store.loadSentences("abc")?.map(\.translation), result.map(\.translation))
    }

    func testRerecognizeReplacesSentencesInRangeWithFreshIDs() async throws {
        let url = try makeAudio()
        let recognizer = RangeRecognizer()
        let translator = FakeTranslator(batchSize: 10)
        translator.reply = { "번역(\($0))" }
        let pipeline = Pipeline(store: store, makeRecognizer: { _ in recognizer }, makeTranslator: { _ in translator })
        let result = try await pipeline.rerecognize(sentences, from: 9.5, to: 15.5, url: url, options: JobOptions(), fingerprint: "abc")

        XCTAssertEqual(result.map(\.source), ["一", "新しい台詞です。", "四"])
        XCTAssertEqual(result.map(\.translation), ["하나", "번역(新しい台詞です。)", "넷"])
        XCTAssertEqual(Set(result.map(\.id)).count, result.count, "번호가 겹치면 안 된다")
        XCTAssertEqual(result[1].id, 4)
        // 앞뒤 0.5초 여유를 포함해 구간만 디코딩했는지 확인한다.
        XCTAssertEqual(recognizer.chunkStart, 9.0, accuracy: 0.01)
        XCTAssertEqual(recognizer.chunkDuration, 7.0, accuracy: 0.1)
        XCTAssertEqual(result[1].start, 10.0, accuracy: 0.01, "구간 시작 오프셋이 반영돼야 한다")
        XCTAssertEqual(translator.requests.flatMap { $0.items.map(\.id) }, [4], "새 문장만 번역한다")
    }

    func testReviseContextSavesResultAndRemembersItWasDone() async throws {
        let reviser = FakeReviser()
        reviser.replies = [1: Revision(id: 1, action: .fix, translation: "다듬은 둘", reason: "이름 표기 통일")]
        var pipeline = Pipeline(store: store, makeRecognizer: { _ in FakeRecognizer() }, makeTranslator: { _ in FakeTranslator() })
        pipeline.makeReviser = { _ in reviser }
        try store.save(JobState(fingerprint: "abc", sourcePath: "/a.mkv", duration: 30))
        let progress = ProgressBox()
        let (result, summary) = try await pipeline.reviseContext(sentences, options: JobOptions(), fingerprint: "abc") { progress.add($0) }

        XCTAssertEqual(result.map(\.translation), ["하나", "다듬은 둘", "셋", "넷"])
        XCTAssertEqual(summary.revised, 1)
        XCTAssertEqual(store.loadSentences("abc")?[1].translation, "다듬은 둘")
        XCTAssertEqual(progress.values.last, 1)
        XCTAssertNotNil(store.loadState("abc")?.revisionKey)
    }

    func testReviseContextWithoutEngineExplainsWhy() async {
        let pipeline = Pipeline(store: store, makeRecognizer: { _ in FakeRecognizer() }, makeTranslator: { _ in FakeTranslator() })
        do {
            _ = try await pipeline.reviseContext(sentences, options: JobOptions(), fingerprint: "abc")
            XCTFail("실패해야 한다")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("문맥 다듬기"))
        }
    }
}

final class RangeRecognizer: SpeechRecognizer, @unchecked Sendable {
    let modelKey = "range"
    let usesHints = false
    let pendingDownloadMB = 0
    var chunkStart = 0.0
    var chunkDuration = 0.0

    func prepare(progress: @escaping @Sendable (Double, String) -> Void) async throws {}

    func transcribe(_ chunk: AudioChunk, hints: String, progress: @escaping @Sendable (Double) -> Void) async throws -> [Segment] {
        chunkStart = chunk.startTime
        chunkDuration = chunk.duration
        return [Segment(start: chunk.startTime + 1, end: chunk.startTime + 3, text: "新しい台詞です。")]
    }
}
