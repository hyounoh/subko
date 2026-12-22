import Foundation

/// 검수 화면에서 쓰는 부분 작업: 구간만 다시 번역하거나 다시 인식한다(FR-25).
extension Pipeline {
    /// 시작 전에 보여줄 예상 소요 시간(초). 실행 중에는 실측 속도로 바뀐다.
    public static func estimatedSeconds(duration: Double, options: JobOptions) -> Double {
        let translation = duration * (options.translator == .claude ? 0.02 : 0.004)
            + (options.revisesContext ? duration * 0.02 : 0)
        guard options.source.isRecognition else { return max(5, translation) }
        return max(10, duration * options.preset.estimatedRealtimeFactor + translation)
    }

    /// 지정한 문장만 다시 번역한다. 용어집을 고친 뒤 해당 구간에 반영할 때 쓴다.
    public func retranslate(_ sentences: [Sentence], ids: Set<Int>, options: JobOptions, fingerprint: String) async throws -> [Sentence] {
        do {
            let translator = try makeTranslator(options)
            var translation = options.translation
            translation.sourceHints = options.hints.trimmingCharacters(in: .whitespacesAndNewlines)
            let result = try await TranslationRunner(translator: translator, options: translation).run(sentences, only: ids)
            try store.saveSentences(result, fingerprint: fingerprint)
            return result
        } catch is CancellationError {
            throw SubKoError.cancelled
        }
    }

    /// 이미 번역한 문장 전체를 영상 흐름에 비추어 다듬는다. 받아쓰기와 번역은 다시 하지 않는다.
    /// 도중에 실패하면 그때까지 고친 결과를 저장하고, 요약에 실패 까닭을 담아 돌려준다.
    public func reviseContext(
        _ sentences: [Sentence], options: JobOptions, fingerprint: String,
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> (sentences: [Sentence], summary: RevisionSummary) {
        do {
            let reviser = try contextReviser(for: options)
            var translation = options.translation
            translation.sourceHints = options.hints.trimmingCharacters(in: .whitespacesAndNewlines)
            let (result, summary) = try await RevisionRunner(reviser: reviser, options: translation).run(sentences) { _, fraction in
                progress(fraction)
            }
            try store.saveSentences(result, fingerprint: fingerprint)
            if summary.failure == nil, var state = store.loadState(fingerprint) {
                state.revisionKey = Self.revisionKey(reviser: reviser, translationKey: state.translationKey, sentences: result)
                try store.save(state)
            }
            return (result, summary)
        } catch is CancellationError {
            throw SubKoError.cancelled
        }
    }

    /// 지정한 시간 구간의 소리만 다시 인식해, 그 구간의 문장을 새 결과로 바꾸고 번역한다.
    public func rerecognize(
        _ sentences: [Sentence], from start: Double, to end: Double,
        url: URL, options: JobOptions, fingerprint: String
    ) async throws -> [Sentence] {
        do {
            let info = try MediaProbe.probe(url)
            guard let track = info.audioTracks.first(where: { $0.index == options.audioTrackIndex }) ?? info.preferredAudioTrack else {
                throw SubKoError.noAudioTrack
            }
            // 앞뒤로 조금 여유를 둬야 첫 단어와 끝 단어가 잘리지 않는다.
            let padding = 0.5
            let clipStart = max(0, start - padding)
            let clipEnd = min(max(info.duration, end), end + padding)
            let decoder = try AudioDecoder(url: url, streamIndex: track.index, startTime: clipStart, duration: clipEnd - clipStart)
            defer { decoder.stop() }
            var samples: [Float] = []
            while let block = try decoder.read() {
                try Task.checkCancellation()
                samples += block
            }
            guard !samples.isEmpty else { throw SubKoError.mediaFailure("선택한 구간의 소리를 읽지 못했습니다.") }
            let chunk = AudioChunk(index: 0, startTime: clipStart, samples: samples, sampleRate: AudioDecoder.sampleRate)
            let recognizer = makeRecognizer(options.preset)
            try await recognizer.prepare { _, _ in }
            let raw = try await recognizer.transcribe(chunk, hints: options.recognitionHints) { _ in }
            let segments = HallucinationFilter.filter(raw) { chunk.rms(from: $0, to: $1) }

            // 구간과 겹치는 기존 문장을 빼고, 새 문장에 겹치지 않는 번호를 준다.
            var kept = sentences.filter { $0.end <= start || $0.start >= end }
            var nextID = (sentences.map(\.id).max() ?? -1) + 1
            var newIDs: Set<Int> = []
            for var sentence in SentenceBuilder.build(from: segments) {
                sentence.id = nextID
                newIDs.insert(nextID)
                nextID += 1
                kept.append(sentence)
            }
            kept.sort { $0.start < $1.start }
            guard !newIDs.isEmpty else {
                try store.saveSentences(kept, fingerprint: fingerprint)
                return kept
            }
            return try await retranslate(kept, ids: newIDs, options: options, fingerprint: fingerprint)
        } catch is CancellationError {
            throw SubKoError.cancelled
        }
    }
}
