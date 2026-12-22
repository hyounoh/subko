import Foundation

/// 속도·정확도 프리셋(FR-07). 실제 모델은 품질 스파이크 결과로 정했다(docs/quality-spike.md).
public enum ModelPreset: String, Codable, CaseIterable, Sendable {
    case fast
    case balanced
    case accurate

    public var label: String {
        switch self {
        case .fast: return "빠름"
        case .balanced: return "균형"
        case .accurate: return "정확"
        }
    }

    /// argmaxinc/whisperkit-coreml 저장소의 모델 이름.
    public var modelName: String {
        switch self {
        case .fast: return "openai_whisper-large-v3-v20240930_turbo_632MB"
        case .balanced: return "openai_whisper-large-v3-v20240930_turbo"
        case .accurate: return "openai_whisper-large-v3_turbo"
        }
    }

    /// 처음 내려받을 때의 대략적인 용량(MB). 사전 고지와 저장 공간 확인에 쓴다.
    public var downloadSizeMB: Int {
        switch self {
        case .fast: return 650
        case .balanced: return 1_650
        case .accurate: return 3_100
        }
    }

    public var summary: String {
        switch self {
        case .fast: return "가장 빠르고 용량이 작습니다. 대사가 또렷한 영상에 적합합니다."
        case .balanced: return "속도와 정확도의 균형이 좋은 기본값입니다."
        case .accurate: return "가장 정확하지만 느리고 용량이 큽니다. 빠른 대사나 배경음이 많은 영상에 씁니다."
        }
    }

    /// 시작 전 예상 시간 계산에 쓰는 초깃값(처리 시간 ÷ 영상 길이). 실행 중에는 실측값으로 바뀐다.
    public var estimatedRealtimeFactor: Double {
        switch self {
        case .fast: return 0.06
        case .balanced: return 0.08
        case .accurate: return 0.25
        }
    }
}

/// 교체 가능한 음성 인식 엔진. WhisperKit 외의 엔진(whisper.cpp 등)으로 바꿀 수 있게 분리했다.
public protocol SpeechRecognizer: AnyObject, Sendable {
    /// 인식 결과 캐시를 구분하는 키(모델 이름 등).
    var modelKey: String { get }
    /// 인식 힌트를 실제로 반영하는 엔진인지 여부. 반영하지 않으면 힌트가 바뀌어도 다시 인식하지 않는다.
    var usesHints: Bool { get }
    /// 모델이 아직 기기에 없으면 내려받아야 하는 용량(MB). 이미 있으면 0.
    var pendingDownloadMB: Int { get }
    /// 모델을 내려받고 불러온다. 진행률(0~1)과 상태 문구를 알린다.
    func prepare(progress: @escaping @Sendable (Double, String) -> Void) async throws
    /// 청크 하나를 인식한다. 돌려주는 시각은 영상 전체 기준이다. progress는 청크 안에서의 진행률(0~1)이다.
    func transcribe(_ chunk: AudioChunk, hints: String, progress: @escaping @Sendable (Double) -> Void) async throws -> [Segment]
}
