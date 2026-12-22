import Foundation

/// 문맥 다듬기 한 구간의 요청. 영상 전체를 참고 자료로 주고, 그 가운데 일부만 검토하게 한다.
public struct RevisionRequest: Sendable {
    /// 영상 전체 문장. 구간마다 같은 내용이어야 한다(프롬프트 캐시).
    public var sentences: [Sentence]
    /// 이번에 검토할 문장의 id.
    public var targetIDs: [Int]
    /// 검토에 앞서 정한 표기 기준(이름 표기, 호칭, 해설 말투). 구간끼리 같은 결정을 하게 한다.
    public var guide: String
    public var options: TranslationOptions

    public init(sentences: [Sentence], targetIDs: [Int], guide: String, options: TranslationOptions) {
        self.sentences = sentences
        self.targetIDs = targetIDs
        self.guide = guide
        self.options = options
    }
}

/// 문장 하나에 대한 판단.
public struct Revision: Sendable, Hashable {
    public enum Action: String, Sendable {
        /// 번역을 고친다.
        case fix
        /// 받아쓴 말 자체가 앞뒤와 맞지 않아 사람이 확인해야 한다. 번역은 건드리지 않는다.
        case flag
    }

    public var id: Int
    public var action: Action
    public var translation: String
    public var reason: String

    public init(id: Int, action: Action, translation: String, reason: String) {
        self.id = id
        self.action = action
        self.translation = translation
        self.reason = reason
    }
}

/// 다듬기 엔진이 이 구간을 다루기를 거절했다. 그 구간만 건너뛰고 나머지는 계속한다.
public struct ContextRevisionRefused: Error {
    public init() {}
}

/// 교체 가능한 문맥 다듬기 엔진.
public protocol ContextReviser: Sendable {
    /// 다듬기를 이미 끝냈는지 구분하는 데 쓰는 이름.
    var identifier: String { get }
    var displayName: String { get }
    func prepare() async throws
    /// 영상 전체를 보고 표기 기준을 정한다.
    func makeGuide(sentences: [Sentence], options: TranslationOptions) async throws -> String
    /// 고치거나 표시할 문장만 돌려준다. 그대로 둘 문장은 넣지 않는다.
    func revise(_ request: RevisionRequest) async throws -> [Revision]
}

public struct RevisionSummary: Sendable, Hashable {
    /// 번역을 고친 문장 수.
    public var revised: Int
    /// 사람이 확인해야 한다고 표시한 문장 수.
    public var flagged: Int
    /// 엔진이 거절해 건너뛴 구간 수.
    public var skippedSections: Int
    /// 도중에 실패했으면 그 까닭. 실패 전까지 고친 것은 남아 있다.
    public var failure: String?

    public init(revised: Int, flagged: Int, skippedSections: Int, failure: String?) {
        self.revised = revised
        self.flagged = flagged
        self.skippedSections = skippedSections
        self.failure = failure
    }

    public init(of sentences: [Sentence], skippedSections: Int = 0, failure: String? = nil) {
        self.init(
            revised: sentences.filter(\.isRevised).count,
            flagged: sentences.filter { $0.flags.contains(.contextMismatch) }.count,
            skippedSections: skippedSections, failure: failure
        )
    }

    /// 화면과 명령줄에 보여줄 한 줄 요약.
    public var message: String {
        var parts: [String] = []
        switch (revised, flagged) {
        case (0, 0): parts.append("흐름에 맞지 않는 곳을 찾지 못했습니다.")
        case (_, 0): parts.append("\(revised)곳을 고쳤습니다.")
        case (0, _): parts.append("\(flagged)곳에 확인 표시를 붙였습니다.")
        default: parts.append("\(revised)곳을 고치고 \(flagged)곳에 확인 표시를 붙였습니다.")
        }
        if skippedSections > 0 {
            parts.append("Claude가 다루기를 거절한 \(skippedSections)개 구간은 건너뛰었습니다.")
        }
        if let failure {
            parts.append("끝까지 하지 못했습니다. \(failure)")
        }
        return parts.joined(separator: " ")
    }
}

/// 번역이 끝난 문장들을 구간으로 나눠 다듬고, 엔진의 답을 검증해 적용한다.
public struct RevisionRunner: Sendable {
    public var reviser: any ContextReviser
    public var options: TranslationOptions
    /// 한 번에 검토하게 할 문장 수.
    public var sectionSize = 80

    public init(reviser: any ContextReviser, options: TranslationOptions) {
        self.reviser = reviser
        self.options = options
    }

    /// 사람이 직접 고친 문장과 번역이 빈 문장은 건드리지 않는다.
    /// 도중에 실패하면 던지지 않고, 그때까지 고친 결과와 실패 까닭을 돌려준다. 취소만 던진다.
    /// - Parameter onSection: 구간 하나가 끝날 때마다 현재 상태와 진행률(0~1)을 알린다.
    public func run(
        _ sentences: [Sentence],
        onSection: @Sendable ([Sentence], Double) async -> Void = { _, _ in }
    ) async throws -> (sentences: [Sentence], summary: RevisionSummary) {
        var result = sentences
        let targets = result.indices.filter { index in
            !result[index].edited && !result[index].translation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !targets.isEmpty else { return (result, RevisionSummary(of: result)) }
        try await reviser.prepare()

        var skipped = 0
        do {
            let guide: String
            do {
                guide = try await reviser.makeGuide(sentences: sentences, options: options)
            } catch is ContextRevisionRefused {
                guide = ""
            }
            let size = max(1, sectionSize)
            var done = 0
            for sectionStart in stride(from: 0, to: targets.count, by: size) {
                try Task.checkCancellation()
                let section = Array(targets[sectionStart..<min(sectionStart + size, targets.count)])
                // 참고 자료는 처음 상태 그대로 준다. 앞 구간에서 고친 것을 반영하면 구간마다 글이 달라져 캐시가 깨진다.
                let request = RevisionRequest(
                    sentences: sentences, targetIDs: section.map { result[$0].id }, guide: guide, options: options
                )
                do {
                    let revisions = try await reviser.revise(request)
                    apply(revisions, to: &result, section: section)
                } catch is ContextRevisionRefused {
                    skipped += 1
                }
                done += section.count
                await onSection(result, Double(done) / Double(targets.count))
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return (result, RevisionSummary(of: result, skippedSections: skipped, failure: error.localizedDescription))
        }
        return (result, RevisionSummary(of: result, skippedSections: skipped))
    }

    private func apply(_ revisions: [Revision], to sentences: inout [Sentence], section: [Int]) {
        var indexByID: [Int: Int] = [:]
        for index in section {
            indexByID[sentences[index].id] = index
            // 전에 붙인 확인 표시는 이번 판단으로 바꾼다. 고친 번역의 이유는 되돌리기에 필요하니 남긴다.
            sentences[index].flags.remove(.contextMismatch)
            if !sentences[index].isRevised { sentences[index].revisionNote = nil }
        }
        for revision in revisions {
            guard let index = indexByID[revision.id] else { continue }
            let reason = revision.reason.withoutControlCharacters.trimmingCharacters(in: .whitespaces)
            switch revision.action {
            case .flag:
                sentences[index].flags.insert(.contextMismatch)
                if !sentences[index].isRevised { sentences[index].revisionNote = reason }
            case .fix:
                let current = sentences[index].translation
                let text = revision.translation.withoutControlCharacters.trimmingCharacters(in: .whitespacesAndNewlines)
                // 빈 글, 같은 글, 원래보다 지나치게 긴 글은 버린다.
                guard !text.isEmpty, text != current, text.count <= max(40, current.count * 3) else { continue }
                // 여러 번 다듬어도 되돌릴 곳은 맨 처음 번역이다.
                if sentences[index].previousTranslation == nil { sentences[index].previousTranslation = current }
                sentences[index].translation = text
                sentences[index].revisionNote = reason
            }
        }
    }
}
