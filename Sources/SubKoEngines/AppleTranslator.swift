import Foundation
import SubKoCore
import Translation

/// 기기 안에서 끝나는 번역(Apple Translation). 무료이고 오프라인이지만 말투·용어 지시는 따르지 못한다.
/// 화면 없이 세션을 만들려면 macOS 26 이상이 필요하다.
public actor AppleTranslator: Translator {
    public nonisolated let identifier = "apple"
    public nonisolated let displayName = "기기 내 번역 (Apple)"
    public nonisolated let sendsTextOffDevice = false
    public nonisolated let followsInstructions = false
    public nonisolated let preferredBatchSize = 50

    private var session: AnyObject?

    public init() {}

    static let source = Locale.Language(identifier: "ja")
    static let target = Locale.Language(identifier: "ko")

    /// 일본어→한국어 번역 언어가 기기에 설치돼 있는지 확인한다.
    public static func isInstalled() async -> Bool {
        await LanguageAvailability().status(from: source, to: target) == .installed
    }

    public func prepare() async throws {
        guard session == nil else { return }
        guard #available(macOS 26.0, *) else {
            throw SubKoError.translatorUnavailable("기기 내 번역은 macOS 26 이상에서 쓸 수 있습니다. Claude API 번역을 선택하세요.")
        }
        switch await LanguageAvailability().status(from: Self.source, to: Self.target) {
        case .installed:
            session = TranslationSession(installedSource: Self.source, target: Self.target)
        case .supported:
            throw SubKoError.translatorUnavailable("일본어·한국어 번역 언어가 아직 설치되지 않았습니다. 시스템 설정 > 일반 > 언어 및 지역 > 번역 언어에서 두 언어를 내려받은 뒤 다시 시도하세요.")
        default:
            throw SubKoError.translatorUnavailable("이 기기에서는 일본어→한국어 기기 내 번역을 지원하지 않습니다. Claude API 번역을 선택하세요.")
        }
    }

    public func translate(_ request: TranslationRequest) async throws -> [Int: String] {
        guard let session = session as? TranslationSession else {
            throw SubKoError.translatorUnavailable("번역 준비가 끝나지 않았습니다.")
        }
        let requests = request.items.map {
            TranslationSession.Request(sourceText: $0.text, clientIdentifier: String($0.id))
        }
        do {
            var output: [Int: String] = [:]
            for response in try await session.translations(from: requests) {
                if let raw = response.clientIdentifier, let id = Int(raw) {
                    output[id] = response.targetText
                }
            }
            return output
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw SubKoError.translationFailure(error.localizedDescription)
        }
    }
}
