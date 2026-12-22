import XCTest
@testable import SubKoCore

/// 청크마다 정해진 대사를 돌려주는 가짜 인식기. 지정한 청크에서 실패하게 할 수 있다.
final class FakeRecognizer: SpeechRecognizer, @unchecked Sendable {
    var modelKey = "fake-model"
    var usesHints = false
    var pendingDownloadMB = 0
    var transcribed: [Int] = []
    var failAtChunk: Int?
    var prepared = 0
    var onChunk: (Int) -> Void = { _ in }

    func prepare(progress: @escaping @Sendable (Double, String) -> Void) async throws {
        prepared += 1
    }

    func transcribe(_ chunk: AudioChunk, hints: String, progress: @escaping @Sendable (Double) -> Void) async throws -> [Segment] {
        if failAtChunk == chunk.index {
            throw SubKoError.recognitionFailure("의도한 실패")
        }
        transcribed.append(chunk.index)
        onChunk(chunk.index)
        return [Segment(start: chunk.startTime + 0.5, end: chunk.startTime + 2, text: "台詞\(chunk.index)です。")]
    }
}

final class PipelineTests: XCTestCase {
    var workDirectory: URL!
    var store: JobStore!

    override func setUpWithError() throws {
        try XCTSkipIf((try? MediaTools.locate("ffmpeg")) == nil, "ffmpeg가 없어 건너뜁니다")
        workDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("subko-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: true)
        store = JobStore(root: workDirectory.appendingPathComponent("cache"))
    }

    override func tearDownWithError() throws {
        if let workDirectory { try? FileManager.default.removeItem(at: workDirectory) }
    }

    /// 톤과 무음이 번갈아 나오는 시험용 영상을 만든다. 일본어·영어 두 오디오 트랙과 일본어 자막 트랙을 넣을 수 있다.
    private func makeMedia(name: String = "sample.mkv", seconds: Int = 40, subtitles: String? = nil) throws -> URL {
        let url = workDirectory.appendingPathComponent(name)
        let ffmpeg = try MediaTools.locate("ffmpeg")
        var arguments = [
            "-v", "error", "-y",
            "-f", "lavfi", "-i", "sine=frequency=440:duration=\(seconds),volume='if(lt(mod(t,10),8),1,0)':eval=frame",
            "-f", "lavfi", "-i", "sine=frequency=880:duration=\(seconds)",
        ]
        if let subtitles {
            let subtitleURL = workDirectory.appendingPathComponent("embedded-source.srt")
            try SubtitleFile.write(subtitles, to: subtitleURL)
            arguments += ["-i", subtitleURL.path, "-map", "1:a", "-map", "0:a", "-map", "2:s",
                          "-metadata:s:s:0", "language=jpn", "-c:s", "srt"]
        } else {
            arguments += ["-map", "1:a", "-map", "0:a"]
        }
        arguments += ["-metadata:s:a:0", "language=eng", "-metadata:s:a:1", "language=jpn", "-c:a", "flac", url.path]
        let result = try MediaTools.run(ffmpeg, arguments)
        XCTAssertEqual(result.status, 0, result.stderr)
        return url
    }

    private func makePipeline(_ recognizer: any SpeechRecognizer, _ translator: FakeTranslator) -> Pipeline {
        var pipeline = Pipeline(store: store, makeRecognizer: { _ in recognizer }, makeTranslator: { _ in translator })
        pipeline.chunkOptions.minDuration = 8
        pipeline.chunkOptions.maxDuration = 12
        pipeline.workingSpaceMB = 1
        return pipeline
    }

    func testProbeFindsTracksAndPrefersJapaneseAudio() throws {
        let url = try makeMedia(subtitles: "1\n00:00:01,000 --> 00:00:02,000\nこんにちは\n")
        let info = try MediaProbe.probe(url)
        XCTAssertEqual(info.duration, 40, accuracy: 0.5)
        XCTAssertEqual(info.audioTracks.count, 2)
        XCTAssertEqual(info.preferredAudioTrack?.language, "jpn")
        XCTAssertEqual(info.preferredAudioTrack?.index, 1)
        XCTAssertEqual(info.preferredSubtitleTrack?.language, "jpn")
        XCTAssertTrue(info.hasTranslatableSubtitles)
    }

    func testProbeRejectsMissingAndCorruptFiles() throws {
        XCTAssertThrowsError(try MediaProbe.probe(workDirectory.appendingPathComponent("none.mp4"))) { error in
            XCTAssertEqual(error as? SubKoError, .unreadableFile(workDirectory.appendingPathComponent("none.mp4").path))
        }
        let corrupt = workDirectory.appendingPathComponent("broken.mp4")
        try Data("이건 영상이 아닙니다".utf8).write(to: corrupt)
        XCTAssertThrowsError(try MediaProbe.probe(corrupt))
    }

    func testSidecarDetectionSkipsOwnOutputs() throws {
        let url = try makeMedia()
        for name in ["sample.ja.srt", "sample.srt", "sample.ko.srt", "sample.ko-ja.srt", "other.srt", "sample.txt"] {
            try SubtitleFile.write("1\n00:00:01,000 --> 00:00:02,000\nあ\n", to: workDirectory.appendingPathComponent(name))
        }
        XCTAssertEqual(MediaProbe.sidecarSubtitles(for: url).map(\.lastPathComponent), ["sample.ja.srt", "sample.srt"])
    }

    func testDecoderStreamsSelectedTrackAndCanSeek() throws {
        let url = try makeMedia()
        let decoder = try AudioDecoder(url: url, streamIndex: 1)
        var total = 0
        var quietSamples = 0
        while let samples = try decoder.read(maxSamples: 16_000) {
            total += samples.count
            quietSamples += samples.filter { abs($0) < 0.001 }.count
        }
        XCTAssertEqual(Double(total) / 16_000, 40, accuracy: 0.2)
        // 일본어 트랙(1번)은 10초마다 2초씩 무음이다. 0번 트랙이었다면 무음이 없다.
        XCTAssertEqual(Double(quietSamples) / 16_000, 8, accuracy: 1)

        let seeking = try AudioDecoder(url: url, streamIndex: 1, startTime: 30)
        var rest = 0
        while let samples = try seeking.read() { rest += samples.count }
        XCTAssertEqual(Double(rest) / 16_000, 10, accuracy: 0.2)
    }

    func testDecoderReportsFailureForBadStream() throws {
        let url = try makeMedia()
        let decoder = try AudioDecoder(url: url, streamIndex: 9)
        XCTAssertThrowsError(try { while try decoder.read() != nil {} }())
    }

    func testFullRunWritesOutputsNextToVideo() async throws {
        let url = try makeMedia()
        let recognizer = FakeRecognizer()
        let translator = FakeTranslator(batchSize: 10)
        translator.reply = { "번역: \($0)" }
        var options = JobOptions()
        options.outputs = [.korean, .japanese, .dual, .vtt]
        let stages = StageRecorder()
        let result = try await makePipeline(recognizer, translator).run(url, options: options) { stages.add($0) }

        XCTAssertEqual(result.outputs.map(\.lastPathComponent), ["sample.ko.srt", "sample.ja.srt", "sample.ko-ja.srt", "sample.ko.vtt"])
        XCTAssertGreaterThanOrEqual(recognizer.transcribed.count, 3, "40초 영상은 8~12초 단위로 여러 구간이 된다")
        XCTAssertEqual(result.recognizedChunks, recognizer.transcribed.count)
        XCTAssertEqual(result.reusedChunks, 0)

        let korean = try SubtitleFile.read(url: result.outputs[0])
        // 마지막 구간은 무음뿐이라 거기서 나온 대사는 환각 필터가 버린다.
        XCTAssertEqual(korean.count, recognizer.transcribed.count - 1)
        XCTAssertLessThan(korean.last!.start, 38)
        XCTAssertEqual(korean[0].text, "번역: 台詞0です。")
        XCTAssertEqual(korean[0].start, 0.5, accuracy: 0.01)
        // 두 번째 구간의 시각에는 구간 시작 오프셋이 더해져 있어야 한다.
        XCTAssertGreaterThan(korean[1].start, 8)
        let dual = try SubtitleFile.read(url: result.outputs[2])
        XCTAssertEqual(dual[0].lines, ["台詞0です。", "번역: 台詞0です。"])
        XCTAssertTrue(try String(contentsOf: result.outputs[3], encoding: .utf8).hasPrefix("WEBVTT"))

        XCTAssertEqual(stages.stages, [.analyze, .prepare, .recognize, .translate, .reflow, .done])
        XCTAssertEqual(stages.fractions, stages.fractions.sorted(), "진행률은 뒤로 가지 않는다")
        XCTAssertEqual(stages.fractions.last, 1)
    }

    func testResumeAfterFailureSkipsFinishedChunks() async throws {
        let url = try makeMedia()
        let first = FakeRecognizer()
        first.failAtChunk = 2
        var options = JobOptions()
        do {
            _ = try await makePipeline(first, FakeTranslator()).run(url, options: options)
            XCTFail("세 번째 구간에서 실패해야 한다")
        } catch {
            XCTAssertEqual(error as? SubKoError, .recognitionFailure("의도한 실패"))
        }
        XCTAssertEqual(first.transcribed, [0, 1])
        XCTAssertFalse(FileManager.default.fileExists(atPath: Exporter.outputURL(for: url, kind: .korean).path))

        let second = FakeRecognizer()
        let result = try await makePipeline(second, FakeTranslator()).run(url, options: options)
        XCTAssertFalse(second.transcribed.contains(0))
        XCTAssertFalse(second.transcribed.contains(1))
        XCTAssertEqual(second.transcribed.first, 2)
        XCTAssertEqual(result.reusedChunks, 2)
        // 이어 붙인 결과는 한 번에 끝낸 결과와 같아야 한다.
        let resumed = try SubtitleFile.read(url: result.outputs[0])
        let cleanStore = JobStore(root: workDirectory.appendingPathComponent("clean-cache"))
        var cleanPipeline = makePipeline(FakeRecognizer(), FakeTranslator())
        cleanPipeline.store = cleanStore
        options.overwrite = true
        let clean = try SubtitleFile.read(url: try await cleanPipeline.run(url, options: options).outputs[0])
        XCTAssertEqual(resumed.map(\.text), clean.map(\.text))
        for (lhs, rhs) in zip(resumed, clean) {
            XCTAssertEqual(lhs.start, rhs.start, accuracy: 0.05)
        }
    }

    func testRerunReusesRecognitionAndTranslation() async throws {
        let url = try makeMedia()
        var options = JobOptions()
        _ = try await makePipeline(FakeRecognizer(), FakeTranslator()).run(url, options: options)
        let recognizer = FakeRecognizer()
        let translator = FakeTranslator()
        options.overwrite = true
        let result = try await makePipeline(recognizer, translator).run(url, options: options)
        XCTAssertTrue(recognizer.transcribed.isEmpty)
        XCTAssertEqual(recognizer.prepared, 0, "캐시가 있으면 모델을 불러오지 않는다")
        XCTAssertTrue(translator.requests.isEmpty)
        XCTAssertGreaterThan(result.reusedChunks, 0)
    }

    func testChangingToneRetranslatesButKeepsEditsAndRecognition() async throws {
        let url = try makeMedia()
        var options = JobOptions()
        let first = try await makePipeline(FakeRecognizer(), FakeTranslator()).run(url, options: options)
        var edited = first.sentences
        edited[0].translation = "사람이 고친 번역"
        edited[0].edited = true
        try store.saveSentences(edited, fingerprint: first.fingerprint)

        options.translation.tone = .banmal
        options.overwrite = true
        let recognizer = FakeRecognizer()
        let translator = FakeTranslator(batchSize: 50)
        translator.reply = { "반말: \($0)" }
        let result = try await makePipeline(recognizer, translator).run(url, options: options)
        XCTAssertTrue(recognizer.transcribed.isEmpty)
        XCTAssertEqual(result.sentences[0].translation, "사람이 고친 번역")
        XCTAssertTrue(result.sentences[1].translation.hasPrefix("반말: "))
    }

    func testChangingModelDiscardsOldRecognition() async throws {
        let url = try makeMedia()
        var options = JobOptions()
        _ = try await makePipeline(FakeRecognizer(), FakeTranslator()).run(url, options: options)
        let other = FakeRecognizer()
        other.modelKey = "another-model"
        options.overwrite = true
        _ = try await makePipeline(other, FakeTranslator()).run(url, options: options)
        XCTAssertEqual(other.transcribed.first, 0)
    }

    func testRefusesToOverwriteExistingOutputWithoutTouchingIt() async throws {
        let url = try makeMedia()
        let existing = Exporter.outputURL(for: url, kind: .korean)
        try SubtitleFile.write("원래 있던 자막", to: existing)
        let recognizer = FakeRecognizer()
        do {
            _ = try await makePipeline(recognizer, FakeTranslator()).run(url, options: JobOptions())
            XCTFail("덮어쓰기를 거부해야 한다")
        } catch {
            XCTAssertEqual(error as? SubKoError, .outputExists("sample.ko.srt"))
        }
        XCTAssertEqual(try String(contentsOf: existing, encoding: .utf8), "원래 있던 자막")
        XCTAssertTrue(recognizer.transcribed.isEmpty)
    }

    func testInsufficientDiskFailsBeforeAnyWork() async throws {
        let url = try makeMedia()
        let recognizer = FakeRecognizer()
        recognizer.pendingDownloadMB = 100_000_000
        do {
            _ = try await makePipeline(recognizer, FakeTranslator()).run(url, options: JobOptions())
            XCTFail("공간 부족으로 실패해야 한다")
        } catch SubKoError.insufficientDisk {
            XCTAssertEqual(recognizer.prepared, 0)
            XCTAssertTrue(recognizer.transcribed.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: Exporter.outputURL(for: url, kind: .korean).path))
        }
    }

    func testFileWithoutAudioFailsClearly() async throws {
        let url = workDirectory.appendingPathComponent("silent.mp4")
        let result = try MediaTools.run(try MediaTools.locate("ffmpeg"), [
            "-v", "error", "-y", "-f", "lavfi", "-i", "color=c=black:s=64x64:d=1", "-an", url.path,
        ])
        try XCTSkipIf(result.status != 0, "영상 인코더가 없어 건너뜁니다")
        do {
            _ = try await makePipeline(FakeRecognizer(), FakeTranslator()).run(url, options: JobOptions())
            XCTFail("오디오가 없으면 실패해야 한다")
        } catch {
            XCTAssertEqual(error as? SubKoError, .noAudioTrack)
        }
    }

    func testTranslateOnlyFromEmbeddedSubtitlesSkipsRecognition() async throws {
        let subtitles = "1\n00:00:01,000 --> 00:00:03,000\nこんにちは\n\n2\n00:00:05,500 --> 00:00:07,000\nさようなら\n"
        let url = try makeMedia(subtitles: subtitles)
        let info = try MediaProbe.probe(url)
        var options = JobOptions()
        options.source = .embedded(trackIndex: try XCTUnwrap(info.preferredSubtitleTrack).index)
        let recognizer = FakeRecognizer()
        let translator = FakeTranslator(batchSize: 10)
        translator.reply = { $0 == "こんにちは" ? "안녕하세요" : "안녕히 가세요" }
        let result = try await makePipeline(recognizer, translator).run(url, options: options)
        XCTAssertTrue(recognizer.transcribed.isEmpty)
        XCTAssertEqual(recognizer.prepared, 0)
        let cues = try SubtitleFile.read(url: result.outputs[0])
        XCTAssertEqual(cues.map(\.text), ["안녕하세요", "안녕히 가세요"])
        XCTAssertEqual(cues[1].start, 5.5, accuracy: 0.01, "기존 자막의 타임코드를 그대로 쓴다")
    }

    func testTranslateOnlyFromSidecarFile() async throws {
        let url = try makeMedia()
        let sidecar = workDirectory.appendingPathComponent("sample.ja.srt")
        try SubtitleFile.write("1\n00:00:02,000 --> 00:00:04,000\nありがとう\n", to: sidecar)
        var options = JobOptions()
        options.source = .sidecar(path: sidecar.path)
        let translator = FakeTranslator()
        translator.reply = { _ in "고마워요" }
        let result = try await makePipeline(FakeRecognizer(), translator).run(url, options: options)
        XCTAssertEqual(try SubtitleFile.read(url: result.outputs[0]).map(\.text), ["고마워요"])
    }

    func testTranslationFailureKeepsFinishedBatchesForRetry() async throws {
        let url = try makeMedia()
        let failing = FakeTranslator(batchSize: 1)
        failing.failOnCall = 3
        do {
            _ = try await makePipeline(FakeRecognizer(), failing).run(url, options: JobOptions())
            XCTFail("번역이 실패해야 한다")
        } catch {
            XCTAssertEqual(error as? SubKoError, .translationFailure("의도한 실패"))
        }
        let retry = FakeTranslator(batchSize: 1)
        let recognizer = FakeRecognizer()
        _ = try await makePipeline(recognizer, retry).run(url, options: JobOptions())
        XCTAssertTrue(recognizer.transcribed.isEmpty, "실패한 단계부터 다시 시작한다")
        XCTAssertFalse(retry.requests.flatMap { $0.items.map(\.id) }.contains(0))
        XCTAssertFalse(retry.requests.flatMap { $0.items.map(\.id) }.contains(1))
    }

    func testCancellationStopsAndKeepsFinishedChunks() async throws {
        let url = try makeMedia()
        let recognizer = SlowRecognizer()
        let pipeline = makePipeline(recognizer, FakeTranslator())
        let task = Task { try await pipeline.run(url, options: JobOptions()) }
        await recognizer.waitUntilSecondChunkStarts()
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("취소돼야 한다")
        } catch {
            XCTAssertEqual(error as? SubKoError, .cancelled)
        }
        let fingerprint = try Fingerprint.of(file: url)
        XCTAssertEqual(store.loadState(fingerprint)?.chunks.map(\.index), [0], "끝난 구간의 결과는 남는다")
        XCTAssertFalse(FileManager.default.fileExists(atPath: Exporter.outputURL(for: url, kind: .korean).path))
    }

    func testFileDisappearingMidRunStopsWithoutMarkingCompleteThenResumes() async throws {
        let url = try makeMedia()
        let hidden = workDirectory.appendingPathComponent("unplugged.mkv")
        let recognizer = FakeRecognizer()
        // 두 번째 구간을 받아쓰는 동안 드라이브가 빠진 것처럼 파일을 치운다.
        recognizer.onChunk = { index in
            if index == 1 { try? FileManager.default.moveItem(at: url, to: hidden) }
        }
        do {
            _ = try await makePipeline(recognizer, FakeTranslator()).run(url, options: JobOptions())
            XCTFail("연결이 끊겼다고 알려야 한다")
        } catch {
            XCTAssertEqual(error as? SubKoError, .volumeDisconnected(url.path))
            XCTAssertTrue(error.localizedDescription.contains("이어서"))
        }
        try FileManager.default.moveItem(at: hidden, to: url)
        let fingerprint = try Fingerprint.of(file: url)
        XCTAssertEqual(store.loadState(fingerprint)?.recognitionComplete, false)

        let second = FakeRecognizer()
        let result = try await makePipeline(second, FakeTranslator()).run(url, options: JobOptions())
        XCTAssertGreaterThan(result.reusedChunks, 0, "다시 연결하면 끝난 구간부터 이어간다")
        XCTAssertFalse(second.transcribed.contains(0))
    }

    func testFingerprintDependsOnContentNotName() throws {
        let url = try makeMedia()
        let copy = workDirectory.appendingPathComponent("renamed.mkv")
        try FileManager.default.copyItem(at: url, to: copy)
        try FileManager.default.setAttributes(
            [.modificationDate: try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate])],
            ofItemAtPath: copy.path
        )
        XCTAssertEqual(try Fingerprint.of(file: url), try Fingerprint.of(file: copy))
        let other = try makeMedia(name: "other.mkv", seconds: 20)
        XCTAssertNotEqual(try Fingerprint.of(file: url), try Fingerprint.of(file: other))
    }

    // MARK: 문맥 다듬기

    private func makePipeline(_ recognizer: any SpeechRecognizer, _ translator: FakeTranslator, reviser: FakeReviser?) -> Pipeline {
        var pipeline = makePipeline(recognizer, translator)
        if let reviser { pipeline.makeReviser = { _ in reviser } }
        return pipeline
    }

    private func revisingOptions() -> JobOptions {
        var options = JobOptions()
        options.revise = true
        return options
    }

    func testReviseStageRunsAfterTranslationAndBeforeExport() async throws {
        let url = try makeMedia()
        let reviser = FakeReviser()
        reviser.replies = [0: Revision(id: 0, action: .fix, translation: "다듬은 번역", reason: "이름 표기 통일")]
        let stages = StageRecorder()
        let result = try await makePipeline(FakeRecognizer(), FakeTranslator(batchSize: 10), reviser: reviser)
            .run(url, options: revisingOptions()) { stages.add($0) }

        XCTAssertEqual(try SubtitleFile.read(url: result.outputs[0])[0].text, "다듬은 번역")
        XCTAssertEqual(result.revision?.revised, 1)
        XCTAssertNil(result.revision?.failure)
        XCTAssertEqual(stages.stages, [.analyze, .prepare, .recognize, .translate, .revise, .reflow, .done])
        XCTAssertEqual(stages.fractions, stages.fractions.sorted(), "진행률은 뒤로 가지 않는다")
        let saved = try XCTUnwrap(store.loadSentences(result.fingerprint))
        XCTAssertEqual(saved[0].previousTranslation, "번역(台詞0です。)")
    }

    func testWithoutReviseOptionNothingIsRevised() async throws {
        let url = try makeMedia()
        let reviser = FakeReviser()
        let result = try await makePipeline(FakeRecognizer(), FakeTranslator(), reviser: reviser).run(url, options: JobOptions())
        XCTAssertTrue(reviser.requests.isEmpty)
        XCTAssertNil(result.revision)
    }

    func testRerunDoesNotReviseTheSameTranslationsTwice() async throws {
        let url = try makeMedia()
        let first = FakeReviser()
        first.replies = [0: Revision(id: 0, action: .fix, translation: "다듬은 번역", reason: "")]
        var options = revisingOptions()
        _ = try await makePipeline(FakeRecognizer(), FakeTranslator(), reviser: first).run(url, options: options)

        let second = FakeReviser()
        options.overwrite = true
        let result = try await makePipeline(FakeRecognizer(), FakeTranslator(), reviser: second).run(url, options: options)
        XCTAssertTrue(second.requests.isEmpty)
        XCTAssertEqual(second.guideCalls, 0)
        XCTAssertEqual(try SubtitleFile.read(url: result.outputs[0])[0].text, "다듬은 번역")
        XCTAssertEqual(result.revision?.revised, 1, "전에 다듬은 결과를 그대로 알려 준다")
    }

    func testTurningReviseOnLaterRevisesAnAlreadyTranslatedVideoWithoutRecognizingAgain() async throws {
        let url = try makeMedia()
        _ = try await makePipeline(FakeRecognizer(), FakeTranslator(), reviser: nil).run(url, options: JobOptions())

        let recognizer = FakeRecognizer()
        let translator = FakeTranslator()
        let reviser = FakeReviser()
        reviser.replies = [0: Revision(id: 0, action: .fix, translation: "다듬은 번역", reason: "")]
        var options = revisingOptions()
        options.overwrite = true
        let result = try await makePipeline(recognizer, translator, reviser: reviser).run(url, options: options)

        XCTAssertTrue(recognizer.transcribed.isEmpty)
        XCTAssertTrue(translator.requests.isEmpty)
        XCTAssertEqual(try SubtitleFile.read(url: result.outputs[0])[0].text, "다듬은 번역")
    }

    func testReviseFailureStillWritesSubtitlesAndRetriesNextTime() async throws {
        let url = try makeMedia()
        let failing = FakeReviser()
        failing.failOnCall = 1
        var options = revisingOptions()
        let result = try await makePipeline(FakeRecognizer(), FakeTranslator(), reviser: failing).run(url, options: options)

        XCTAssertTrue(FileManager.default.fileExists(atPath: result.outputs[0].path))
        XCTAssertEqual(try SubtitleFile.read(url: result.outputs[0])[0].text, "번역(台詞0です。)")
        XCTAssertTrue(try XCTUnwrap(result.revision?.failure).contains("의도한 실패"))

        let retry = FakeReviser()
        options.overwrite = true
        _ = try await makePipeline(FakeRecognizer(), FakeTranslator(), reviser: retry).run(url, options: options)
        XCTAssertFalse(retry.requests.isEmpty, "실패한 다듬기는 다음 실행에서 다시 한다")
    }

    func testReviseWithoutEngineFailsBeforeAnyRecognition() async throws {
        let url = try makeMedia()
        let recognizer = FakeRecognizer()
        do {
            _ = try await makePipeline(recognizer, FakeTranslator(), reviser: nil).run(url, options: revisingOptions())
            XCTFail("다듬기 엔진이 없으면 시작하지 않아야 한다")
        } catch {
            XCTAssertTrue(recognizer.transcribed.isEmpty)
            XCTAssertTrue(error.localizedDescription.contains("문맥 다듬기"))
        }
    }

    func testChangingToneRetranslatesAndRevisesAgain() async throws {
        let url = try makeMedia()
        let first = FakeReviser()
        first.replies = [0: Revision(id: 0, action: .fix, translation: "다듬은 번역", reason: "")]
        var options = revisingOptions()
        _ = try await makePipeline(FakeRecognizer(), FakeTranslator(), reviser: first).run(url, options: options)

        let second = FakeReviser()
        options.overwrite = true
        options.translation.tone = .banmal
        let result = try await makePipeline(FakeRecognizer(), FakeTranslator(), reviser: second).run(url, options: options)
        XCTAssertFalse(second.requests.isEmpty)
        XCTAssertNil(result.sentences[0].previousTranslation, "새로 번역한 줄에는 예전 다듬기 흔적이 남지 않는다")
    }
}

final class StageRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var stages: [Stage] = []
    private(set) var fractions: [Double] = []

    func add(_ progress: JobProgress) {
        lock.lock()
        defer { lock.unlock() }
        if stages.last != progress.stage { stages.append(progress.stage) }
        fractions.append(progress.fraction)
    }
}

/// 두 번째 구간에서 취소될 때까지 기다리는 인식기.
final class SlowRecognizer: SpeechRecognizer, @unchecked Sendable {
    let modelKey = "slow"
    let usesHints = false
    let pendingDownloadMB = 0
    private let started = AsyncStream<Void>.makeStream()

    func prepare(progress: @escaping @Sendable (Double, String) -> Void) async throws {}

    func waitUntilSecondChunkStarts() async {
        for await _ in started.stream { return }
    }

    func transcribe(_ chunk: AudioChunk, hints: String, progress: @escaping @Sendable (Double) -> Void) async throws -> [Segment] {
        if chunk.index >= 1 {
            started.continuation.yield()
            try await Task.sleep(nanoseconds: 30_000_000_000)
        }
        return [Segment(start: chunk.startTime, end: chunk.startTime + 1, text: "台詞")]
    }
}
