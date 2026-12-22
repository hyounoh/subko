import Foundation

/// 번역기에 한 번에 넘기는 묶음. 앞 문맥을 함께 줘서 대명사·말투·생략된 주어가 이어지게 한다.
public struct TranslationRequest: Sendable {
    public struct Item: Sendable, Hashable {
        public var id: Int
        public var text: String
    }

    public var items: [Item]
    /// 바로 앞 문장들(원문, 번역). 번역 대상은 아니고 참고용이다.
    public var context: [(source: String, translation: String)]
    public var options: TranslationOptions

    public init(items: [Item], context: [(source: String, translation: String)] = [], options: TranslationOptions) {
        self.items = items
        self.context = context
        self.options = options
    }
}

/// 교체 가능한 번역 제공자.
public protocol Translator: Sendable {
    /// 캐시 키와 화면 표시에 쓰는 이름.
    var identifier: String { get }
    var displayName: String { get }
    /// 자막 텍스트가 기기 밖으로 나가는지 여부. true면 시작 전에 고지한다.
    var sendsTextOffDevice: Bool { get }
    /// 말투·용어집·간결화 지시를 직접 따를 수 있는지 여부.
    var followsInstructions: Bool { get }
    /// 한 번에 묶어 보내기 좋은 문장 수.
    var preferredBatchSize: Int { get }
    func prepare() async throws
    func translate(_ request: TranslationRequest) async throws -> [Int: String]
}

/// 문장 목록을 묶음으로 나눠 번역하고, 결과를 검증해 검수 표시를 붙인다.
public struct TranslationRunner: Sendable {
    public var translator: any Translator
    public var options: TranslationOptions
    public var contextSize = 3

    public init(translator: any Translator, options: TranslationOptions) {
        self.translator = translator
        self.options = options
    }

    /// - Parameters:
    ///   - only: 지정하면 해당 문장만 다시 번역한다(구간 재번역).
    ///   - onBatch: 묶음 하나가 끝날 때마다 현재 상태와 진행률(0~1)을 알린다. 중간 저장에 쓴다.
    public func run(
        _ sentences: [Sentence], only: Set<Int>? = nil,
        onBatch: @Sendable ([Sentence], Double) async -> Void = { _, _ in }
    ) async throws -> [Sentence] {
        var result = sentences
        let pending = result.indices.filter { index in
            let sentence = result[index]
            if let only { return only.contains(sentence.id) }
            return sentence.translation.isEmpty && !sentence.edited
        }
        guard !pending.isEmpty else { return result }
        try await translator.prepare()
        let batchSize = max(1, translator.preferredBatchSize)
        var done = 0
        for batchStart in stride(from: 0, to: pending.count, by: batchSize) {
            try Task.checkCancellation()
            let batch = Array(pending[batchStart..<min(batchStart + batchSize, pending.count)])
            let contextRange = max(0, batch[0] - contextSize)..<batch[0]
            let context = contextRange.map { (source: result[$0].source, translation: result[$0].translation) }
            let items = batch.map { index in
                TranslationRequest.Item(id: result[index].id, text: prepared(result[index].source))
            }
            var translated = try await translator.translate(TranslationRequest(items: items, context: context, options: options))
            // 빠진 문장은 한 번 더 따로 요청한다.
            let missing = items.filter { (translated[$0.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            if !missing.isEmpty, missing.count < items.count {
                let retry = try await translator.translate(TranslationRequest(items: missing, context: context, options: options))
                translated.merge(retry) { _, new in new }
            }
            for index in batch {
                let text = (translated[result[index].id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                result[index].translation = text
                result[index].edited = false
                result[index].clearRevisionMarks()
                result[index].flags = flags(for: result[index])
            }
            done += batch.count
            await onBatch(result, Double(done) / Double(pending.count))
        }
        return result
    }

    private func prepared(_ source: String) -> String {
        translator.followsInstructions ? source : options.glossary.substitute(in: source)
    }

    /// 인식 단계의 표시는 유지하고, 번역 결과에 따른 표시를 새로 계산한다.
    func flags(for sentence: Sentence) -> Set<ReviewFlag> {
        var flags = sentence.flags.intersection([.lowConfidence])
        if sentence.translation.isEmpty { flags.insert(.empty) }
        for entry in options.glossary.matches(in: sentence.source) where !sentence.translation.contains(entry.target) {
            _ = entry
            flags.insert(.glossaryMissed)
            break
        }
        if !TranslationChecks.numbersPreserved(source: sentence.source, translation: sentence.translation) {
            flags.insert(.numberMismatch)
        }
        if !translator.followsInstructions, TranslationChecks.hasCulturalExpression(sentence.source) {
            flags.insert(.culturalExpression)
        }
        return flags
    }
}

public enum TranslationChecks {
    /// 원문의 두 자리 이상 숫자가 번역에도 그대로 있는지 확인한다(전각 숫자는 반각으로 바꿔 비교).
    public static func numbersPreserved(source: String, translation: String) -> Bool {
        let sourceNumbers = numbers(in: source).filter { $0.count >= 2 }
        guard !sourceNumbers.isEmpty else { return true }
        let translated = Set(numbers(in: translation))
        return sourceNumbers.allSatisfy { translated.contains($0) }
    }

    static func numbers(in text: String) -> [String] {
        let halfwidth = String(text.unicodeScalars.map { scalar -> Character in
            if (0xFF10...0xFF19).contains(scalar.value), let digit = Unicode.Scalar(scalar.value - 0xFF10 + 0x30) {
                return Character(digit)
            }
            return Character(scalar)
        })
        return halfwidth.replacingOccurrences(of: ",", with: "")
            .components(separatedBy: CharacterSet.decimalDigits.inverted)
            .filter { !$0.isEmpty }
    }

    /// 의성어·의태어처럼 같은 가나 두 글자가 되풀이되는 표현(ドキドキ, わくわく)을 찾는다.
    public static func hasCulturalExpression(_ source: String) -> Bool {
        source.range(of: "([ぁ-んァ-ヶ]{2})\\1", options: .regularExpression) != nil
    }
}
