import Foundation

/// 인식 엔진이 돌려주는 단어(일본어에서는 토큰 묶음) 단위 타임스탬프.
public struct Word: Codable, Hashable, Sendable {
    public var text: String
    public var start: Double
    public var end: Double
    public var probability: Double

    public init(text: String, start: Double, end: Double, probability: Double = 1) {
        self.text = text
        self.start = start
        self.end = end
        self.probability = probability
    }
}

/// 인식 엔진의 원시 세그먼트. 시간은 영상 전체 기준 초 단위다.
public struct Segment: Codable, Hashable, Sendable {
    public var start: Double
    public var end: Double
    public var text: String
    public var words: [Word]
    public var avgLogProb: Double
    public var noSpeechProb: Double
    public var compressionRatio: Double

    public init(
        start: Double, end: Double, text: String, words: [Word] = [],
        avgLogProb: Double = 0, noSpeechProb: Double = 0, compressionRatio: Double = 1
    ) {
        self.start = start
        self.end = end
        self.text = text
        self.words = words
        self.avgLogProb = avgLogProb
        self.noSpeechProb = noSpeechProb
        self.compressionRatio = compressionRatio
    }

    public func shifted(by offset: Double) -> Segment {
        var copy = self
        copy.start += offset
        copy.end += offset
        copy.words = words.map { Word(text: $0.text, start: $0.start + offset, end: $0.end + offset, probability: $0.probability) }
        return copy
    }
}

/// 검수 화면에서 우선순위를 높일 이유.
public enum ReviewFlag: String, Codable, Hashable, Sendable, CaseIterable {
    case lowConfidence      // 인식 신뢰도 낮음 (빠른 대사·겹침·배경음)
    case readingSpeed       // 읽기 속도 초과
    case lineTooLong        // 줄 길이 초과
    case empty              // 빈 큐
    case glossaryMissed     // 용어집 표기가 번역에 반영되지 않음
    case numberMismatch     // 원문과 번역의 숫자가 다름
    case culturalExpression // 의성어·말장난 등 기기 내 번역이 약한 표현
    case contextMismatch    // 받아쓴 말이 앞뒤 흐름과 맞지 않음 (문맥 다듬기가 붙인다)

    public var label: String {
        switch self {
        case .lowConfidence: return "인식 불확실"
        case .readingSpeed: return "읽기 속도 초과"
        case .lineTooLong: return "줄이 김"
        case .empty: return "빈 자막"
        case .glossaryMissed: return "용어집 미반영"
        case .numberMismatch: return "숫자 불일치"
        case .culturalExpression: return "표현 확인 필요"
        case .contextMismatch: return "문맥 확인 필요"
        }
    }
}

/// 번역 단위가 되는 일본어 문장. 자막 재구성의 시간 기준이기도 하다.
public struct Sentence: Codable, Hashable, Sendable, Identifiable {
    public var id: Int
    public var start: Double
    public var end: Double
    public var source: String
    public var words: [Word]
    public var translation: String
    public var flags: Set<ReviewFlag>
    /// 사용자가 검수 화면에서 직접 고친 번역인지 여부. 재번역 시 덮어쓰지 않는다.
    public var edited: Bool
    /// 문맥 다듬기가 고치기 전의 번역. 되돌릴 때 쓴다. 다듬지 않은 문장은 nil이다.
    /// 예전에 저장한 작업 기록에는 없는 값이라 옵셔널로 둔다.
    public var previousTranslation: String?
    /// 문맥 다듬기가 남긴 이유(고친 까닭 또는 확인이 필요한 까닭).
    public var revisionNote: String?

    public init(
        id: Int, start: Double, end: Double, source: String, words: [Word] = [],
        translation: String = "", flags: Set<ReviewFlag> = [], edited: Bool = false
    ) {
        self.id = id
        self.start = start
        self.end = end
        self.source = source
        self.words = words
        self.translation = translation
        self.flags = flags
        self.edited = edited
    }

    public var duration: Double { max(0, end - start) }

    /// 문맥 다듬기가 번역을 고친 문장인지.
    public var isRevised: Bool { previousTranslation != nil }

    /// 문맥 다듬기가 고친 번역을 고치기 전으로 되돌린다.
    public mutating func revertRevision() {
        guard let previousTranslation else { return }
        translation = previousTranslation
        clearRevisionMarks()
    }

    /// 새로 번역하거나 사람이 직접 고친 문장에서 다듬기 흔적을 지운다.
    public mutating func clearRevisionMarks() {
        previousTranslation = nil
        revisionNote = nil
        flags.remove(.contextMismatch)
    }
}

/// 화면에 표시되는 자막 한 개.
public struct Cue: Codable, Hashable, Sendable {
    public var start: Double
    public var end: Double
    public var lines: [String]
    /// 이 큐가 만들어진 문장 id들. 검수 화면에서 원문과 연결한다.
    public var sentenceIDs: [Int]

    public init(start: Double, end: Double, lines: [String], sentenceIDs: [Int] = []) {
        self.start = start
        self.end = end
        self.lines = lines
        self.sentenceIDs = sentenceIDs
    }

    public var text: String { lines.joined(separator: "\n") }
    public var duration: Double { max(0, end - start) }
}

public enum SubKoError: LocalizedError, Equatable {
    case toolMissing(String)
    case unreadableFile(String)
    case noAudioTrack
    case insufficientDisk(neededMB: Int, availableMB: Int)
    case mediaFailure(String)
    case recognitionFailure(String)
    case translationFailure(String)
    case translatorUnavailable(String)
    case revisionFailure(String)
    case volumeDisconnected(String)
    case outputExists(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .toolMissing(let tool):
            return "\(tool)를 찾을 수 없습니다. 터미널에서 `brew install ffmpeg`로 설치한 뒤 다시 시도하세요."
        case .unreadableFile(let path):
            return "파일을 읽을 수 없습니다: \(path)"
        case .noAudioTrack:
            return "이 파일에는 오디오 트랙이 없습니다. 다른 파일을 선택하세요."
        case .insufficientDisk(let needed, let available):
            return "저장 공간이 부족합니다. 약 \(needed)MB가 필요하지만 \(available)MB만 남아 있습니다. 공간을 확보한 뒤 다시 시도하세요."
        case .mediaFailure(let message):
            return "영상에서 소리를 읽는 중 문제가 생겼습니다. \(message)"
        case .recognitionFailure(let message):
            return "음성 인식에 실패했습니다. \(message)"
        case .translationFailure(let message):
            return "번역에 실패했습니다. \(message)"
        case .translatorUnavailable(let message):
            return message
        case .revisionFailure(let message):
            return "문맥 다듬기에 실패했습니다. \(message)"
        case .volumeDisconnected(let path):
            return "파일이 있는 드라이브 연결이 끊겼습니다(\(path)). 다시 연결한 뒤 이어서 진행할 수 있습니다."
        case .outputExists(let name):
            return "같은 이름의 자막 파일(\(name))이 이미 있습니다. 덮어쓰려면 덮어쓰기를 허용하세요."
        case .cancelled:
            return "작업을 취소했습니다."
        }
    }
}
