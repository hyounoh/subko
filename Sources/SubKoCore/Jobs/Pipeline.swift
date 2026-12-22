import Foundation

public enum Stage: String, Codable, Sendable, CaseIterable {
    case analyze
    case prepare
    case recognize
    case translate
    case revise
    case reflow
    case done

    /// 화면에 보여줄 평이한 이름. 기술 용어는 쓰지 않는다.
    public var label: String {
        switch self {
        case .analyze: return "영상 살펴보는 중"
        case .prepare: return "인식 준비 중"
        case .recognize: return "음성 받아쓰는 중"
        case .translate: return "한국어로 옮기는 중"
        case .revise: return "앞뒤 흐름에 맞게 고치는 중"
        case .reflow: return "자막 다듬는 중"
        case .done: return "완료"
        }
    }
}

public struct JobProgress: Sendable {
    public var stage: Stage
    /// 전체 작업 기준 진행률(0~1).
    public var fraction: Double
    /// 예상 남은 시간(초). 아직 알 수 없으면 nil.
    public var remaining: Double?
    public var detail: String
}

public struct JobResult: Sendable {
    public var fingerprint: String
    public var outputs: [URL]
    public var sentences: [Sentence]
    public var report: QualityReport
    public var elapsed: Double
    /// 이번 실행에서 실제로 인식한 구간 수와, 캐시에서 다시 쓴 구간 수.
    public var recognizedChunks: Int
    public var reusedChunks: Int
    public var mediaDuration: Double
    /// 문맥 다듬기 결과. 다듬기를 켜지 않았으면 nil.
    public var revision: RevisionSummary?
}

/// 분석 → 추출 → 인식 → 번역 → 재구성 → 내보내기를 한 번에 수행한다.
/// 구간(청크)마다 결과를 저장하므로, 중단·종료·크래시 뒤에 다시 실행하면 끝난 곳부터 이어간다.
public struct Pipeline: Sendable {
    public var store: JobStore
    public var makeRecognizer: @Sendable (ModelPreset) -> any SpeechRecognizer
    public var makeTranslator: @Sendable (JobOptions) throws -> any Translator
    /// 문맥 다듬기 엔진. 없으면 다듬기를 켠 작업은 시작하지 않는다.
    public var makeReviser: (@Sendable (JobOptions) throws -> any ContextReviser)?
    public var chunkOptions = AudioChunker.Options()
    /// 모델 다운로드 외에 캐시와 결과물에 필요한 여유 공간(MB).
    public var workingSpaceMB = 200

    public init(
        store: JobStore = JobStore(),
        makeRecognizer: @escaping @Sendable (ModelPreset) -> any SpeechRecognizer,
        makeTranslator: @escaping @Sendable (JobOptions) throws -> any Translator
    ) {
        self.store = store
        self.makeRecognizer = makeRecognizer
        self.makeTranslator = makeTranslator
    }

    public func run(
        _ url: URL, options: JobOptions,
        progress: @escaping @Sendable (JobProgress) -> Void = { _ in }
    ) async throws -> JobResult {
        do {
            return try await perform(url, options: options, progress: progress)
        } catch is CancellationError {
            throw SubKoError.cancelled
        }
    }

    private func perform(
        _ url: URL, options: JobOptions, progress: @escaping @Sendable (JobProgress) -> Void
    ) async throws -> JobResult {
        let started = Date()
        progress(JobProgress(stage: .analyze, fraction: 0, remaining: nil, detail: ""))

        // 원본을 건드리기 전에 실패할 수 있는 조건을 먼저 확인한다.
        let info = try MediaProbe.probe(url)
        if !options.overwrite, let existing = Exporter.existingOutputs(for: url, kinds: options.outputs).first {
            throw SubKoError.outputExists(existing.lastPathComponent)
        }
        // 다듬기를 켰는데 쓸 수 없으면, 오래 걸리는 받아쓰기를 시작하기 전에 알린다.
        let reviser = options.revisesContext ? try contextReviser(for: options) : nil
        let fingerprint = try Fingerprint.of(file: url)
        var state = store.loadState(fingerprint)
            ?? JobState(fingerprint: fingerprint, sourcePath: url.path, duration: info.duration)
        state.sourcePath = url.path
        state.duration = info.duration

        var recognized = 0
        var reused = 0
        var sentences: [Sentence]

        switch options.source {
        case .recognize:
            (sentences, recognized, reused) = try await recognize(
                url: url, info: info, options: options, state: &state, progress: progress
            )
        case .embedded(let trackIndex):
            guard let track = info.subtitleTracks.first(where: { $0.index == trackIndex }), track.isText else {
                throw SubKoError.mediaFailure("번역할 수 있는 자막 트랙을 찾지 못했습니다.")
            }
            sentences = try existingSubtitles(key: "embedded:\(trackIndex)", state: &state) {
                try MediaProbe.extractSubtitles(from: url, track: track)
            }
        case .sidecar(let path):
            sentences = try existingSubtitles(key: "sidecar:\(path)", state: &state) {
                try MediaProbe.readSidecar(URL(fileURLWithPath: path))
            }
        }
        try Task.checkCancellation()

        // 번역
        let translator = try makeTranslator(options)
        // 고유명사 힌트는 번역기에도 넘겨, 잘못 받아쓴 이름을 문맥으로 바로잡게 한다.
        var translation = options.translation
        translation.sourceHints = options.hints.trimmingCharacters(in: .whitespacesAndNewlines)
        let translationKey = "\(translator.identifier)|\(translation.cacheKey)"
        if state.translationKey != translationKey {
            // 조건이 바뀌면 다시 번역하되, 사용자가 직접 고친 문장은 지킨다.
            for index in sentences.indices where !sentences[index].edited {
                sentences[index].translation = ""
            }
            state.translationKey = translationKey
            try store.save(state)
            try store.saveSentences(sentences, fingerprint: fingerprint)
        }
        // 번역과 다듬기가 나눠 쓰는 진행률 구간. 다듬기를 켜면 뒤쪽 40%를 다듬기에 준다.
        let translateBase = options.source.isRecognition ? 0.88 : 0.05
        let textSpan = options.source.isRecognition ? 0.10 : 0.92
        let translateSpan = reviser == nil ? textSpan : textSpan * 0.6
        let translateStarted = Date()
        progress(JobProgress(stage: .translate, fraction: translateBase, remaining: nil, detail: translator.displayName))
        let runner = TranslationRunner(translator: translator, options: translation)
        let storeCopy = store
        sentences = try await runner.run(sentences) { current, fraction in
            try? storeCopy.saveSentences(current, fingerprint: fingerprint)
            let elapsed = Date().timeIntervalSince(translateStarted)
            let remaining = fraction > 0.02 ? elapsed / fraction * (1 - fraction) : nil
            progress(JobProgress(
                stage: .translate, fraction: translateBase + translateSpan * fraction,
                remaining: remaining, detail: translator.displayName
            ))
        }
        try store.saveSentences(sentences, fingerprint: fingerprint)
        try Task.checkCancellation()

        // 문맥 다듬기
        var revision: RevisionSummary?
        if let reviser {
            let key = Self.revisionKey(reviser: reviser, translationKey: translationKey, sentences: sentences)
            if state.revisionKey == key {
                revision = RevisionSummary(of: sentences)
            } else {
                let reviseBase = translateBase + translateSpan
                let reviseSpan = textSpan - translateSpan
                progress(JobProgress(stage: .revise, fraction: reviseBase, remaining: nil, detail: reviser.displayName))
                let (revised, summary) = try await RevisionRunner(reviser: reviser, options: translation).run(sentences) { _, fraction in
                    progress(JobProgress(
                        stage: .revise, fraction: reviseBase + reviseSpan * fraction, remaining: nil, detail: reviser.displayName
                    ))
                }
                sentences = revised
                revision = summary
                try store.saveSentences(sentences, fingerprint: fingerprint)
                // 실패한 다듬기는 끝낸 것으로 적지 않아, 다음 실행에서 다시 한다. 자막은 지금 상태로 내보낸다.
                if summary.failure == nil {
                    state.revisionKey = key
                    try store.save(state)
                }
            }
            try Task.checkCancellation()
        }

        // 재구성과 내보내기
        progress(JobProgress(stage: .reflow, fraction: 0.98, remaining: 1, detail: ""))
        let outputs = try Exporter.export(sentences, for: url, kinds: options.outputs, rules: options.rules)
        let cues = KoreanReflow.buildCues(from: sentences, rules: options.rules)
        let report = QualityCheck.evaluate(cues, rules: options.rules)
        try store.save(state)
        progress(JobProgress(stage: .done, fraction: 1, remaining: 0, detail: ""))
        return JobResult(
            fingerprint: fingerprint, outputs: outputs, sentences: sentences, report: report,
            elapsed: Date().timeIntervalSince(started), recognizedChunks: recognized, reusedChunks: reused,
            mediaDuration: info.duration, revision: revision
        )
    }

    // MARK: 문맥 다듬기

    func contextReviser(for options: JobOptions) throws -> any ContextReviser {
        guard let makeReviser else {
            throw SubKoError.translatorUnavailable("문맥 다듬기를 쓸 수 없습니다. Claude API 키를 설정했는지 확인하세요.")
        }
        return try makeReviser(options)
    }

    /// 같은 원문과 같은 번역 조건으로 이미 다듬었는지 알아보는 키.
    /// 번역 글은 넣지 않는다. 다듬고 나면 번역이 바뀌므로, 넣으면 실행할 때마다 다시 다듬게 된다.
    static func revisionKey(reviser: any ContextReviser, translationKey: String, sentences: [Sentence]) -> String {
        let sources = sentences.map { "\($0.id):\($0.source)" }.joined(separator: "\n")
        return "\(reviser.identifier)|\(translationKey)|\(Fingerprint.hex(of: Data(sources.utf8), length: 12))"
    }

    // MARK: 이미 있는 자막

    private func existingSubtitles(key: String, state: inout JobState, load: () throws -> [Cue]) throws -> [Sentence] {
        if state.recognitionKey == key, state.recognitionComplete, let cached = store.loadSentences(state.fingerprint) {
            return cached
        }
        let cues = try load()
        guard !cues.isEmpty else {
            throw SubKoError.mediaFailure("자막에서 읽을 수 있는 대사가 없습니다.")
        }
        let sentences = SentenceBuilder.build(fromCues: cues)
        state.recognitionKey = key
        state.recognitionComplete = true
        state.chunks = []
        state.translationKey = ""
        try store.save(state)
        try store.saveSentences(sentences, fingerprint: state.fingerprint)
        return sentences
    }

    // MARK: 음성 인식

    private func recognize(
        url: URL, info: MediaInfo, options: JobOptions, state: inout JobState,
        progress: @escaping @Sendable (JobProgress) -> Void
    ) async throws -> (sentences: [Sentence], recognized: Int, reused: Int) {
        guard let track = info.audioTracks.first(where: { $0.index == options.audioTrackIndex }) ?? info.preferredAudioTrack else {
            throw SubKoError.noAudioTrack
        }
        let recognizer = makeRecognizer(options.preset)
        let hints = options.recognitionHints
        let hintsKey = recognizer.usesHints ? Fingerprint.hex(of: Data(hints.utf8), length: 8) : "-"
        let key = "\(recognizer.modelKey)|track\(track.index)|\(hintsKey)"
        let fingerprint = state.fingerprint

        if state.recognitionKey != key {
            store.clearChunks(fingerprint)
            state.recognitionKey = key
            state.chunks = []
            state.recognitionComplete = false
            state.translationKey = ""
            try store.save(state)
        }
        if state.recognitionComplete, let cached = store.loadSentences(fingerprint) {
            return (cached, 0, state.chunks.count)
        }

        // 디스크에 실제로 남아 있는 청크까지만 이어서 쓴다.
        var completed: [JobState.ChunkRecord] = []
        for record in state.chunks.sorted(by: { $0.index < $1.index }) {
            guard record.index == completed.count, store.loadChunk(index: record.index, fingerprint: fingerprint) != nil else { break }
            completed.append(record)
        }
        state.chunks = completed
        let reused = completed.count
        let resumeTime = completed.last?.end ?? 0

        let available = JobStore.availableMB(at: store.root)
        let needed = recognizer.pendingDownloadMB + workingSpaceMB
        guard available >= needed else {
            throw SubKoError.insufficientDisk(neededMB: needed, availableMB: available)
        }

        let duration = max(info.duration, 1)
        let base = 0.03
        let span = 0.85
        progress(JobProgress(stage: .prepare, fraction: 0, remaining: nil, detail: ""))
        try await recognizer.prepare { fraction, message in
            progress(JobProgress(stage: .prepare, fraction: base * fraction, remaining: nil, detail: message))
        }
        try Task.checkCancellation()

        let decoder = try AudioDecoder(url: url, streamIndex: track.index, startTime: resumeTime)
        defer { decoder.stop() }
        var chunker = AudioChunker(options: chunkOptions, startTime: resumeTime, startIndex: completed.count)
        let recognitionStarted = Date()
        var recognized = 0
        let factor = options.preset.estimatedRealtimeFactor

        @Sendable func report(processedUntil time: Double) {
            let elapsed = Date().timeIntervalSince(recognitionStarted)
            let processed = time - resumeTime
            // 실측 속도가 쌓이기 전에는 프리셋의 예상 속도를 쓴다.
            let rate = processed > 30 && elapsed > 1 ? elapsed / processed : factor
            let remaining = max(0, duration - time) * rate + duration * 0.01
            progress(JobProgress(
                stage: .recognize, fraction: base + span * min(1, time / duration),
                remaining: remaining, detail: ""
            ))
        }

        func process(_ chunk: AudioChunk) async throws {
            try Task.checkCancellation()
            let raw = try await recognizer.transcribe(chunk, hints: hints) { fraction in
                report(processedUntil: chunk.startTime + chunk.duration * fraction)
            }
            let filtered = HallucinationFilter.filter(raw) { start, end in chunk.rms(from: start, to: end) }
            try store.saveChunk(filtered, index: chunk.index, fingerprint: fingerprint)
            state.chunks.append(JobState.ChunkRecord(index: chunk.index, start: chunk.startTime, end: chunk.endTime))
            try store.save(state)
            recognized += 1
            report(processedUntil: chunk.endTime)
        }

        report(processedUntil: resumeTime)
        while let samples = try decoder.read() {
            try Task.checkCancellation()
            for chunk in chunker.append(samples) {
                try await process(chunk)
            }
        }
        // 처리 중에 드라이브가 분리되면 ffmpeg가 오류 없이 일찍 끝날 수 있다.
        // 잘린 결과를 완료로 기록하지 않도록, 파일이 아직 읽히는지 확인한다.
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            throw SubKoError.volumeDisconnected(url.path)
        }
        if let last = chunker.finish() {
            try await process(last)
        }

        var segments: [Segment] = []
        for record in state.chunks.sorted(by: { $0.index < $1.index }) {
            segments += store.loadChunk(index: record.index, fingerprint: fingerprint) ?? []
        }
        let sentences = SentenceBuilder.build(from: segments)
        state.recognitionComplete = true
        try store.save(state)
        try store.saveSentences(sentences, fingerprint: fingerprint)
        return (sentences, recognized, reused)
    }
}
