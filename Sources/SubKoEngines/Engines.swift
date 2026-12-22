import Foundation
import SubKoCore

/// 실제 엔진(WhisperKit, Apple 번역, Claude API)을 연결한 파이프라인을 만든다.
public enum Engines {
    public static func translator(for options: JobOptions) throws -> any Translator {
        switch options.translator {
        case .apple:
            return AppleTranslator()
        case .claude:
            guard let key = Keychain.claudeAPIKey(), !key.isEmpty else {
                throw SubKoError.translatorUnavailable("Claude API 키가 없습니다. 설정에서 키를 입력하거나 기기 내 번역을 선택하세요.")
            }
            return ClaudeTranslator(apiKey: key, model: options.claudeModel)
        }
    }

    /// 문맥 다듬기는 영상 전체를 읽고 판단해야 해서 Claude API로만 한다.
    public static func reviser(for options: JobOptions) throws -> any ContextReviser {
        guard let key = Keychain.claudeAPIKey(), !key.isEmpty else {
            throw SubKoError.translatorUnavailable("문맥 다듬기에는 Claude API 키가 필요합니다. 설정에서 키를 입력하세요.")
        }
        return ClaudeReviser(apiKey: key, model: options.claudeModel)
    }

    public static func pipeline(store: JobStore = JobStore()) -> Pipeline {
        var pipeline = Pipeline(
            store: store,
            makeRecognizer: { WhisperKitRecognizer(preset: $0) },
            makeTranslator: { try translator(for: $0) }
        )
        pipeline.makeReviser = { try reviser(for: $0) }
        return pipeline
    }
}
