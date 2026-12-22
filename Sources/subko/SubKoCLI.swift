import ArgumentParser
import Foundation
import SubKoCore
import SubKoEngines

@main
struct SubKo: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "subko",
        abstract: "일본어 영상에서 한국어 자막(SRT)을 만듭니다.",
        subcommands: [Run.self, Transcribe.self, Probe.self, Shift.self, Check.self, CER.self, Key.self],
        defaultSubcommand: Run.self
    )
}

extension ModelPreset: ExpressibleByArgument {}
extension TranslatorKind: ExpressibleByArgument {}
extension Tone: ExpressibleByArgument {}
extension HonorificStyle: ExpressibleByArgument {}

func printError(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

func formatDuration(_ seconds: Double) -> String {
    let total = Int(seconds.rounded())
    if total >= 3600 { return String(format: "%d시간 %d분", total / 3600, (total % 3600) / 60) }
    if total >= 60 { return String(format: "%d분 %d초", total / 60, total % 60) }
    return "\(total)초"
}

struct Run: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "영상에서 한국어 자막을 만듭니다.")

    @Argument(help: "영상 또는 오디오 파일. 여러 개를 주면 차례로 처리합니다.")
    var files: [String]

    @Option(help: "인식 프리셋: fast(빠름), balanced(균형), accurate(정확)")
    var preset: ModelPreset = .balanced

    @Option(help: "번역 제공자: apple(기기 내), claude(Claude API)")
    var translator: TranslatorKind = .apple

    @Option(help: "Claude 모델 이름")
    var claudeModel: String = ClaudeTranslator.defaultModel

    @Option(help: "말투: follow(원문 따름), haeyo, banmal, hapsyo")
    var tone: Tone = .follow

    @Option(help: "호칭: keep(상·군·짱 유지), korean(씨·님으로 변환)")
    var honorifics: HonorificStyle = .keep

    @Option(help: "용어집 파일. 한 줄에 `田中=다나카` 형식")
    var glossary: String?

    @Option(help: "작품·인물 메모(인물별 말투 등). Claude 번역에만 반영됩니다.")
    var notes: String = ""

    @Option(help: "인식 힌트로 쓸 작품명·인물명(일본어 표기)")
    var hints: String = ""

    @Option(help: "내보낼 자막: ko, ja, dual, vtt를 쉼표로 구분")
    var outputs: String = "ko"

    @Option(help: "오디오 스트림 번호(probe로 확인). 생략하면 일본어 트랙을 고릅니다.")
    var track: Int?

    @Flag(help: "내장 자막이나 옆에 있는 일본어 자막이 있으면 음성 인식 없이 번역만 합니다.")
    var useSubtitles = false

    @Option(help: "번역할 일본어 자막 파일을 직접 지정합니다.")
    var subtitleFile: String?

    @Flag(help: "번역이 끝난 뒤 영상 전체 흐름을 보고 이름 표기·호칭·어색한 번역을 고칩니다. Claude API 키가 필요합니다.")
    var revise = false

    @Flag(help: "엄격한 가독성 기준(한 줄 16자, 초당 12자)을 씁니다.")
    var strict = false

    @Flag(help: "같은 이름의 자막 파일이 있으면 덮어씁니다.")
    var overwrite = false

    @Option(help: "작업 캐시 폴더(기본: ~/Library/Application Support/SubKo)")
    var cacheDir: String?

    func parsedOutputs() throws -> Set<OutputKind> {
        let map: [String: OutputKind] = ["ko": .korean, "ja": .japanese, "dual": .dual, "vtt": .vtt]
        var kinds: Set<OutputKind> = []
        for token in outputs.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces).lowercased() }) {
            guard let kind = map[token] else {
                throw ValidationError("알 수 없는 출력 종류입니다: \(token) (ko, ja, dual, vtt 중에서 고르세요)")
            }
            kinds.insert(kind)
        }
        return kinds
    }

    func run() async throws {
        var options = JobOptions()
        options.preset = preset
        options.translator = translator
        options.claudeModel = claudeModel
        options.translation.tone = tone
        options.translation.honorifics = honorifics
        options.translation.styleNotes = notes
        options.hints = hints
        options.audioTrackIndex = track
        options.outputs = try parsedOutputs()
        options.rules = strict ? .strict : .standard
        options.overwrite = overwrite
        options.revise = revise
        if let glossary {
            options.translation.glossary = Glossary(text: try String(contentsOfFile: glossary, encoding: .utf8))
        }
        if translator == .claude {
            printError("안내: Claude API 번역을 쓰면 자막 텍스트가 Anthropic 서버로 전송됩니다. 영상과 음성은 전송되지 않습니다.")
        } else if revise {
            printError("안내: 문맥 다듬기는 받아쓴 원문과 번역 글자를 Anthropic 서버로 전송합니다. 영상과 음성은 전송되지 않습니다.")
        }

        let store = cacheDir.map { JobStore(root: URL(fileURLWithPath: $0)) } ?? JobStore()
        let pipeline = Engines.pipeline(store: store)
        var failures = 0
        for file in files {
            let url = URL(fileURLWithPath: file).standardizedFileURL
            var jobOptions = options
            do {
                if let subtitleFile {
                    jobOptions.source = .sidecar(path: URL(fileURLWithPath: subtitleFile).standardizedFileURL.path)
                } else if useSubtitles {
                    let info = try MediaProbe.probe(url)
                    if let track = info.preferredSubtitleTrack {
                        jobOptions.source = .embedded(trackIndex: track.index)
                        printError("내장 자막(\(track.displayName.withoutControlCharacters))을 번역합니다.")
                    } else if let sidecar = info.sidecarSubtitles.first {
                        jobOptions.source = .sidecar(path: sidecar.path)
                        printError("자막 파일 \(sidecar.lastPathComponent.withoutControlCharacters)을 번역합니다.")
                    } else {
                        printError("쓸 수 있는 일본어 자막이 없어 음성 인식으로 진행합니다.")
                    }
                }
                printError("▶ \(url.lastPathComponent.withoutControlCharacters)")
                let result = try await pipeline.run(url, options: jobOptions) { progress in
                    var line = String(format: "\r  %@ %3d%%", progress.stage.label, Int(progress.fraction * 100))
                    if let remaining = progress.remaining, remaining > 1 { line += " · 남은 시간 약 \(formatDuration(remaining))" }
                    if !progress.detail.isEmpty { line += " · \(progress.detail)" }
                    FileHandle.standardError.write(Data((line + "\u{1B}[K").utf8))
                }
                printError("")
                for output in result.outputs { print(output.path) }
                let speed = result.mediaDuration > 0 ? result.elapsed / result.mediaDuration : 0
                printError(String(
                    format: "  완료: %@ 걸림(영상 길이의 %.2f배) · 자막 %d개 · 읽기 속도 기준 충족 %.1f%% · 확인 필요 %d개",
                    formatDuration(result.elapsed), speed, result.report.cueCount,
                    result.report.readingSpeedCompliance * 100, result.report.flaggedCueCount
                ))
                if let revision = result.revision {
                    printError("  문맥 다듬기: \(revision.message.withoutControlCharacters)")
                }
                if result.reusedChunks > 0 {
                    printError("  이전 작업에서 끝낸 \(result.reusedChunks)개 구간을 다시 쓰고, \(result.recognizedChunks)개 구간만 새로 인식했습니다.")
                }
            } catch {
                printError("")
                printError("  실패: \(error.localizedDescription.withoutControlCharacters)")
                failures += 1
            }
        }
        if failures > 0 { throw ExitCode(1) }
    }
}

struct Transcribe: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "번역 없이 일본어 음성 인식만 실행합니다. 모델 비교(품질 측정)에 씁니다.")

    @Argument var file: String
    @Option(help: "인식 프리셋") var preset: ModelPreset = .balanced
    @Option(help: "프리셋 대신 쓸 WhisperKit 모델 이름(argmaxinc/whisperkit-coreml)") var model: String?
    @Option(help: "인식 힌트") var hints: String = ""
    @Option(help: "오디오 스트림 번호") var track: Int?
    @Option(help: "일본어 자막(SRT)을 저장할 경로") var srt: String?
    @Flag(help: "단어별 시각과 앞 단어와의 간격을 함께 출력합니다.") var words = false

    func run() async throws {
        let url = URL(fileURLWithPath: file).standardizedFileURL
        let info = try MediaProbe.probe(url)
        guard let audio = info.audioTracks.first(where: { $0.index == track }) ?? info.preferredAudioTrack else {
            throw SubKoError.noAudioTrack
        }
        let recognizer = model.map { WhisperKitRecognizer(modelName: $0, expectedDownloadMB: 0) } ?? WhisperKitRecognizer(preset: preset)
        let loadStarted = Date()
        try await recognizer.prepare { fraction, message in
            FileHandle.standardError.write(Data(String(format: "\r  %@ %3d%%\u{1B}[K", message, Int(fraction * 100)).utf8))
        }
        let loadTime = Date().timeIntervalSince(loadStarted)
        let decoder = try AudioDecoder(url: url, streamIndex: audio.index)
        var chunker = AudioChunker()
        var segments: [Segment] = []
        var dropped = 0
        let started = Date()
        func process(_ chunk: AudioChunk) async throws {
            let raw = try await recognizer.transcribe(chunk, hints: hints) { _ in }
            let kept = HallucinationFilter.filter(raw) { start, end in chunk.rms(from: start, to: end) }
            dropped += raw.count - kept.count
            segments += kept
        }
        while let samples = try decoder.read() {
            for chunk in chunker.append(samples) { try await process(chunk) }
        }
        if let last = chunker.finish() { try await process(last) }
        let elapsed = Date().timeIntervalSince(started)
        let sentences = SentenceBuilder.build(from: segments)
        if words {
            for segment in segments {
                print(String(format: "SEG %7.2f → %7.2f  logp=%.2f nsp=%.2f  %@", segment.start, segment.end, segment.avgLogProb, segment.noSpeechProb, segment.text))
            }
            var previousEnd = 0.0
            for word in segments.flatMap(\.words) {
                print(String(format: "%7.2f  +%.2f  d=%.2f  p=%.2f  %@", word.start, word.start - previousEnd, word.end - word.start, word.probability, word.text))
                previousEnd = word.end
            }
        }
        for sentence in sentences {
            print("[\(SubtitleFile.timecode(sentence.start)) → \(SubtitleFile.timecode(sentence.end))] \(sentence.source)")
        }
        if let srt {
            try SubtitleFile.write(SubtitleFile.srt(from: JapaneseCues.buildCues(from: sentences)), to: URL(fileURLWithPath: srt))
        }
        printError(String(
            format: "\n모델 %@ · 불러오기 %.1f초 · 인식 %.1f초(영상 길이의 %.3f배) · 문장 %d개 · 걸러낸 환각 %d개 · 최대 메모리 %dMB",
            recognizer.modelName, loadTime, elapsed, elapsed / max(info.duration, 1), sentences.count, dropped, peakMemoryMB()
        ))
    }
}

/// 이 프로세스가 지금까지 쓴 최대 메모리(MB).
func peakMemoryMB() -> Int {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    return Int(usage.ru_maxrss / 1_048_576)
}

struct Probe: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "파일의 오디오·자막 트랙을 보여줍니다.")

    @Argument var file: String

    func run() throws {
        let info = try MediaProbe.probe(URL(fileURLWithPath: file).standardizedFileURL)
        print("길이: \(formatDuration(info.duration)) · 크기: \(info.fileSize / 1_048_576)MB")
        print("오디오 트랙:")
        for track in info.audioTracks {
            let mark = track.index == info.preferredAudioTrack?.index ? " ← 기본 선택" : ""
            print("  [\(track.index)] \(track.displayName.withoutControlCharacters) (\(track.codec.withoutControlCharacters))\(mark)")
        }
        if info.audioTracks.isEmpty { print("  없음") }
        print("내장 자막:")
        for track in info.subtitleTracks {
            let mark = track.index == info.preferredSubtitleTrack?.index ? " ← 번역만 하기 가능" : ""
            print("  [\(track.index)] \(track.displayName.withoutControlCharacters) (\(track.codec.withoutControlCharacters))\(mark)")
        }
        if info.subtitleTracks.isEmpty { print("  없음") }
        if !info.sidecarSubtitles.isEmpty {
            print("옆에 있는 자막 파일:")
            for url in info.sidecarSubtitles { print("  \(url.lastPathComponent.withoutControlCharacters)") }
        }
    }
}

struct Shift: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "자막 전체의 싱크를 밀리초 단위로 옮깁니다.")

    @Argument var file: String
    @Option(help: "옮길 시간(밀리초). 음수면 앞당깁니다.") var ms: Int
    @Option(help: "저장할 파일. 생략하면 원래 파일을 바꿉니다.") var output: String?

    func run() throws {
        let url = URL(fileURLWithPath: file)
        let cues = SubtitleFile.shifted(try SubtitleFile.read(url: url), byMilliseconds: ms)
        let destination = output.map { URL(fileURLWithPath: $0) } ?? url
        let text = destination.pathExtension.lowercased() == "vtt" ? SubtitleFile.vtt(from: cues) : SubtitleFile.srt(from: cues)
        try SubtitleFile.write(text, to: destination)
        print(destination.path)
    }
}

struct Check: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "자막 파일이 가독성 기준을 지키는지 검사합니다.")

    @Argument var file: String
    @Flag(help: "엄격 기준으로 검사합니다.") var strict = false

    func run() throws {
        let cues = try SubtitleFile.read(url: URL(fileURLWithPath: file))
        let rules: SubtitleRules = strict ? .strict : .standard
        let report = QualityCheck.evaluate(cues, rules: rules)
        print(String(format: "자막 %d개 · 읽기 속도 기준 충족 %.1f%% · 확인 필요 %d개",
                     report.cueCount, report.readingSpeedCompliance * 100, report.flaggedCueCount))
        for issue in report.issues {
            let cue = cues[issue.cueIndex]
            print("  #\(issue.cueIndex + 1) \(SubtitleFile.timecode(cue.start)) \(issue.flag.label): \(issue.detail.withoutControlCharacters) — \(cue.lines.joined(separator: " / ").withoutControlCharacters)")
        }
    }
}

struct CER: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "정답 대본과 인식 결과의 문자 오류율(CER)을 계산합니다.")

    @Option(help: "정답 파일(텍스트 또는 자막)") var reference: String
    @Option(help: "인식 결과 파일(텍스트 또는 자막)") var hypothesis: String

    static func load(_ path: String) throws -> String {
        let url = URL(fileURLWithPath: path)
        if ["srt", "vtt"].contains(url.pathExtension.lowercased()) {
            return try SubtitleFile.read(url: url).map(\.text).joined()
        }
        return try String(contentsOf: url, encoding: .utf8)
    }

    func run() throws {
        let rate = Metrics.characterErrorRate(reference: try Self.load(reference), hypothesis: try Self.load(hypothesis))
        print(String(format: "CER %.2f%%", rate * 100))
    }
}

struct Key: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Claude API 키를 키체인에 저장합니다. 키는 표준 입력으로 받습니다.")

    @Flag(help: "저장된 키를 지웁니다.") var remove = false

    func run() throws {
        if remove {
            Keychain.save("", account: Keychain.claudeAccount)
            print("키를 지웠습니다.")
            return
        }
        printError("Claude API 키를 붙여 넣고 Enter를 누르세요:")
        guard let key = readLine()?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else {
            throw ValidationError("키가 비어 있습니다.")
        }
        guard Keychain.save(key, account: Keychain.claudeAccount) else {
            throw ValidationError("키체인에 저장하지 못했습니다.")
        }
        print("키체인에 저장했습니다.")
    }
}
