import Foundation
import SubKoCore
import WhisperKit

/// WhisperKit(Core ML) 기반 일본어 음성 인식.
/// 인식 언어는 일본어로 고정해 자동 감지 오류를 없앤다(JA-01).
public final class WhisperKitRecognizer: SpeechRecognizer, @unchecked Sendable {
    public let modelName: String
    private let modelsRoot: URL
    private let expectedDownloadMB: Int
    private var kit: WhisperKit?

    public var modelKey: String { "whisperkit:\(modelName)" }
    public var usesHints: Bool { false }

    public init(modelName: String, expectedDownloadMB: Int, modelsRoot: URL = WhisperKitRecognizer.defaultModelsRoot) {
        self.modelName = modelName
        self.expectedDownloadMB = expectedDownloadMB
        self.modelsRoot = modelsRoot
    }

    public convenience init(preset: ModelPreset) {
        self.init(modelName: preset.modelName, expectedDownloadMB: preset.downloadSizeMB)
    }

    public static var defaultModelsRoot: URL {
        JobStore.defaultRoot.appendingPathComponent("models", isDirectory: true)
    }

    /// 다운로드가 끝까지 완료됐음을 표시하는 파일. 중간에 끊긴 다운로드를 완료로 착각하지 않게 한다.
    private var marker: URL { modelsRoot.appendingPathComponent("\(modelName).complete") }

    private var storedFolder: URL? {
        guard let path = try? String(contentsOf: marker, encoding: .utf8),
              FileManager.default.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path)
    }

    public var isDownloaded: Bool { storedFolder != nil }
    public var pendingDownloadMB: Int { isDownloaded ? 0 : expectedDownloadMB }

    public func prepare(progress: @escaping @Sendable (Double, String) -> Void) async throws {
        guard kit == nil else { return }
        do {
            let folder: URL
            if let stored = storedFolder {
                folder = stored
            } else {
                try FileManager.default.createDirectory(at: modelsRoot, withIntermediateDirectories: true)
                progress(0, "인식 모델을 내려받는 중 (약 \(expectedDownloadMB)MB)")
                let size = expectedDownloadMB
                folder = try await WhisperKit.download(variant: modelName, downloadBase: modelsRoot) { download in
                    progress(download.fractionCompleted * 0.9, "인식 모델을 내려받는 중 (약 \(size)MB)")
                }
                try folder.path.write(to: marker, atomically: true, encoding: .utf8)
            }
            progress(0.92, "인식 모델을 불러오는 중")
            // 토크나이저도 앱 전용 폴더에 둔다. 지정하지 않으면 ~/Documents/huggingface를 써서
            // 앱이 문서 폴더 접근 권한을 묻게 된다.
            let config = WhisperKitConfig(
                modelFolder: folder.path, tokenizerFolder: modelsRoot, verbose: false, logLevel: .none,
                prewarm: false, load: true, download: false
            )
            kit = try await WhisperKit(config)
            progress(1, "")
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw SubKoError.recognitionFailure("인식 모델을 준비하지 못했습니다. 네트워크 연결과 저장 공간을 확인하세요. (\(error.localizedDescription))")
        }
    }

    public func transcribe(
        _ chunk: SubKoCore.AudioChunk, hints: String, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> [Segment] {
        guard let kit else {
            throw SubKoError.recognitionFailure("인식 모델이 준비되지 않았습니다.")
        }
        // 순차 처리(.none)를 쓴다. VAD 병렬 분할은 구두점이 빠지고 단어 시각이 뭉개졌다(docs/quality-spike.md).
        // 힌트를 프롬프트로 넣으면 WhisperKit 1.1.1에서 타임스탬프가 몇 초씩 앞당겨지므로 쓰지 않는다.
        let options = DecodingOptions(
            task: .transcribe, language: "ja", temperature: 0,
            usePrefillPrompt: true, detectLanguage: false, skipSpecialTokens: true,
            wordTimestamps: true, chunkingStrategy: ChunkingStrategy.none
        )
        let duration = max(chunk.duration, 0.1)
        do {
            let results = try await kit.transcribe(
                audioArray: chunk.samples, decodeOptions: options, callback: nil,
                segmentCallback: { segments in
                    if let end = segments.map(\.end).max() {
                        progress(min(1, Double(end) / duration))
                    }
                }
            )
            var raw = results.flatMap(\.segments)
            raw = try await recoverOverflowedWindows(raw, in: chunk, kit: kit, options: options)
            return raw.map { Self.convert($0).shifted(by: chunk.startTime) }.sorted { $0.start < $1.start }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw SubKoError.recognitionFailure(error.localizedDescription)
        }
    }

    private static func convert(_ segment: TranscriptionSegment) -> SubKoCore.Segment {
        let words: [Word] = (segment.words ?? []).map { timing in
            Word(text: timing.word, start: Double(timing.start), end: Double(timing.end), probability: Double(timing.probability))
        }
        return SubKoCore.Segment(
            start: Double(segment.start), end: Double(segment.end),
            text: segment.text.trimmingCharacters(in: .whitespacesAndNewlines),
            words: words, avgLogProb: Double(segment.avgLogprob),
            noSpeechProb: Double(segment.noSpeechProb), compressionRatio: Double(segment.compressionRatio)
        )
    }

    /// Whisper는 30초 창 하나에서 약 220토큰까지만 받아쓴다. 대사가 아주 빠르면 한도를 넘겨 창 뒷부분이 통째로 빠진다.
    /// 한도에 닿은 창을 찾아, 조용한 지점에서 반으로 나눠 다시 인식한 결과로 바꾼다.
    private func recoverOverflowedWindows(
        _ segments: [TranscriptionSegment], in chunk: SubKoCore.AudioChunk, kit: WhisperKit, options: DecodingOptions
    ) async throws -> [TranscriptionSegment] {
        let sampleRate = chunk.sampleRate
        let windowSamples = 30 * sampleRate
        var tokensPerWindow: [Int: Int] = [:]
        for segment in segments {
            tokensPerWindow[segment.seek, default: 0] += segment.tokens.count
        }
        let overflowed = tokensPerWindow.filter { $0.value >= Self.overflowTokenCount }.keys.sorted()
        guard !overflowed.isEmpty else { return segments }

        var result = segments.filter { !overflowed.contains($0.seek) }
        for seek in overflowed {
            try Task.checkCancellation()
            let end = min(seek + windowSamples, chunk.samples.count)
            guard end - seek > 4 * sampleRate else { continue }
            let split = Self.quietestSplit(chunk.samples, from: seek, to: end, sampleRate: sampleRate)
            for (lower, upper) in [(seek, split), (split, end)] where upper - lower > sampleRate / 2 {
                let offset = Float(lower) / Float(sampleRate)
                let piece = try await kit.transcribe(audioArray: Array(chunk.samples[lower..<upper]), decodeOptions: options)
                for var segment in piece.flatMap(\.segments) {
                    segment.start += offset
                    segment.end += offset
                    segment.words = segment.words?.map { word in
                        var shifted = word
                        shifted.start += offset
                        shifted.end += offset
                        return shifted
                    }
                    result.append(segment)
                }
            }
        }
        return result.sorted { $0.start < $1.start }
    }

    /// 창 하나가 한도(224토큰)에 닿았다고 보는 기준. 타임스탬프 토큰도 함께 센다.
    static let overflowTokenCount = 205

    /// 구간의 가운데 1/3 안에서 가장 조용한 0.2초 지점을 찾는다.
    static func quietestSplit(_ samples: [Float], from start: Int, to end: Int, sampleRate: Int) -> Int {
        let length = end - start
        let frame = max(1, sampleRate / 5)
        let lower = start + length / 3
        let upper = start + length * 2 / 3
        var best = start + length / 2
        var bestEnergy = Float.infinity
        var position = lower
        while position + frame <= upper {
            var energy: Float = 0
            for index in position..<(position + frame) {
                energy += samples[index] * samples[index]
            }
            if energy < bestEnergy {
                bestEnergy = energy
                best = position + frame / 2
            }
            position += frame / 2
        }
        return best
    }
}
