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

    public static func pipeline(store: JobStore = JobStore()) -> Pipeline {
        Pipeline(
            store: store,
            makeRecognizer: { WhisperKitRecognizer(preset: $0) },
            makeTranslator: { try translator(for: $0) }
        )
    }
}
