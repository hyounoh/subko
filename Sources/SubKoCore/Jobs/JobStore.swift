import Foundation

/// 내보낼 자막 종류(FR-17, FR-18).
public enum OutputKind: String, Codable, CaseIterable, Sendable, Hashable {
    case korean     // 영상명.ko.srt
    case japanese   // 영상명.ja.srt
    case dual       // 영상명.ko-ja.srt
    case vtt        // 영상명.ko.vtt

    public var label: String {
        switch self {
        case .korean: return "한국어 자막 (SRT)"
        case .japanese: return "일본어 원어 자막 (SRT)"
        case .dual: return "이중 자막: 일본어+한국어 (SRT)"
        case .vtt: return "한국어 자막 (WebVTT)"
        }
    }

    var suffix: String {
        switch self {
        case .korean: return "ko.srt"
        case .japanese: return "ja.srt"
        case .dual: return "ko-ja.srt"
        case .vtt: return "ko.vtt"
        }
    }
}

public enum TranslatorKind: String, Codable, CaseIterable, Sendable {
    case apple
    case claude

    public var label: String {
        switch self {
        case .apple: return "기기 내 번역 (Apple)"
        case .claude: return "Claude API"
        }
    }
}

/// 자막의 원문을 어디서 얻을지.
public enum SubtitleSource: Codable, Hashable, Sendable {
    case recognize                 // 음성 인식
    case embedded(trackIndex: Int) // 내장 자막 트랙을 번역만
    case sidecar(path: String)     // 옆에 있는 자막 파일을 번역만

    public var isRecognition: Bool {
        if case .recognize = self { return true }
        return false
    }
}

public struct JobOptions: Codable, Hashable, Sendable {
    public var source: SubtitleSource = .recognize
    /// nil이면 일본어로 추정되는 트랙을 자동으로 고른다.
    public var audioTrackIndex: Int?
    public var preset: ModelPreset = .balanced
    /// 인식 힌트로 쓸 작품명·인물명(JA-05).
    public var hints: String = ""
    public var translator: TranslatorKind = .apple
    public var claudeModel: String = ClaudeTranslator.defaultModel
    public var translation = TranslationOptions()
    public var rules: SubtitleRules = .standard
    public var outputs: Set<OutputKind> = [.korean]
    /// 같은 이름의 자막 파일이 있을 때 덮어쓸지 여부.
    public var overwrite = false
    /// 번역 뒤에 영상 전체 흐름을 보고 번역을 다듬을지. 저장해 둔 예전 설정에는 없는 값이라 옵셔널로 둔다.
    public var revise: Bool?

    public init() {}

    public var revisesContext: Bool { revise ?? false }

    /// 다른 파일의 설정을 그대로 따른다. 파일마다 다른 것(자막 원본, 오디오 트랙, 덮어쓰기 허용)은 바꾸지 않는다.
    public func adoptingSharedSettings(from template: JobOptions) -> JobOptions {
        var result = template
        result.source = source
        result.audioTrackIndex = audioTrackIndex
        result.overwrite = overwrite
        return result
    }

    /// 인식 힌트 전체(직접 입력한 힌트 + 용어집의 원어 표기).
    public var recognitionHints: String {
        [hints.trimmingCharacters(in: .whitespacesAndNewlines), translation.glossary.recognitionHint]
            .filter { !$0.isEmpty }.joined(separator: "、")
    }
}

/// 한 파일에 대한 작업 상태. 디스크에 남겨 재실행 시 이어서 처리한다.
public struct JobState: Codable, Sendable {
    public var fingerprint: String
    public var sourcePath: String
    public var duration: Double
    /// 인식 결과가 어떤 조건(모델·트랙·힌트)으로 만들어졌는지. 달라지면 다시 인식한다.
    public var recognitionKey: String = ""
    /// 인식이 끝난 청크의 구간. 이어서 처리할 때 마지막 청크 끝에서 디코딩을 다시 시작한다.
    public var chunks: [ChunkRecord] = []
    public var recognitionComplete = false
    /// 번역이 어떤 조건(제공자·말투·용어집)으로 만들어졌는지.
    public var translationKey: String = ""
    /// 문맥 다듬기를 어떤 조건(엔진·번역 조건·원문)으로 끝냈는지. 같으면 다시 다듬지 않는다.
    /// 예전 작업 기록에는 없는 값이다. 옵셔널이 아니면 그 기록을 읽지 못해 받아쓴 결과를 버리게 된다.
    public var revisionKey: String?
    public var updatedAt = Date()

    public struct ChunkRecord: Codable, Sendable, Hashable {
        public var index: Int
        public var start: Double
        public var end: Double
    }
}

/// 작업별 캐시 폴더를 관리한다.
/// 구조: <root>/jobs/<지문>/state.json, chunks/0000.json, sentences.json
public struct JobStore: Sendable {
    public let root: URL

    public static var defaultRoot: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("SubKo", isDirectory: true)
    }

    public init(root: URL = JobStore.defaultRoot) {
        self.root = root
    }

    public func directory(for fingerprint: String) -> URL {
        root.appendingPathComponent("jobs/\(fingerprint)", isDirectory: true)
    }

    private func ensure(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private func write<T: Encodable>(_ value: T, to url: URL) throws {
        try ensure(url.deletingLastPathComponent())
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(value).write(to: url, options: .atomic)
    }

    private func read<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(type, from: data)
    }

    // MARK: 상태

    public func loadState(_ fingerprint: String) -> JobState? {
        read(JobState.self, from: directory(for: fingerprint).appendingPathComponent("state.json"))
    }

    public func save(_ state: JobState) throws {
        var copy = state
        copy.updatedAt = Date()
        try write(copy, to: directory(for: state.fingerprint).appendingPathComponent("state.json"))
    }

    // MARK: 청크

    private func chunkURL(_ fingerprint: String, _ index: Int) -> URL {
        directory(for: fingerprint).appendingPathComponent(String(format: "chunks/%04d.json", index))
    }

    public func saveChunk(_ segments: [Segment], index: Int, fingerprint: String) throws {
        try write(segments, to: chunkURL(fingerprint, index))
    }

    public func loadChunk(index: Int, fingerprint: String) -> [Segment]? {
        read([Segment].self, from: chunkURL(fingerprint, index))
    }

    public func clearChunks(_ fingerprint: String) {
        try? FileManager.default.removeItem(at: directory(for: fingerprint).appendingPathComponent("chunks"))
    }

    // MARK: 문장(번역·수정 포함)

    private func sentencesURL(_ fingerprint: String) -> URL {
        directory(for: fingerprint).appendingPathComponent("sentences.json")
    }

    public func saveSentences(_ sentences: [Sentence], fingerprint: String) throws {
        try write(sentences, to: sentencesURL(fingerprint))
    }

    public func loadSentences(_ fingerprint: String) -> [Sentence]? {
        read([Sentence].self, from: sentencesURL(fingerprint))
    }

    public func remove(_ fingerprint: String) {
        try? FileManager.default.removeItem(at: directory(for: fingerprint))
    }

    /// 볼륨에 남은 공간(MB).
    public static func availableMB(at url: URL) -> Int {
        var probe = url
        while !FileManager.default.fileExists(atPath: probe.path), probe.path != "/" {
            probe = probe.deletingLastPathComponent()
        }
        let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return Int((values?.volumeAvailableCapacityForImportantUsage ?? 0) / 1_048_576)
    }
}
