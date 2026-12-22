import Foundation

/// 한국어 말투 기본값(PRD 12.3).
public enum Tone: String, Codable, CaseIterable, Sendable {
    case follow   // 원문의 정중도를 따라간다
    case haeyo    // 해요체로 통일
    case banmal   // 반말로 통일
    case hapsyo   // 합쇼체로 통일

    public var label: String {
        switch self {
        case .follow: return "원문 말투 따르기"
        case .haeyo: return "해요체"
        case .banmal: return "반말"
        case .hapsyo: return "합쇼체"
        }
    }

    var instruction: String {
        switch self {
        case .follow:
            return "원문의 정중도를 따른다. 정중어(です・ます)는 해요체, 반말(タメ口)은 반말, 격식 있는 장면·존경어·겸양어는 합쇼체로 옮긴다. 같은 인물의 말투는 장면이 바뀌지 않는 한 일관되게 유지한다."
        case .haeyo: return "모든 대사를 해요체로 통일한다."
        case .banmal: return "모든 대사를 반말로 통일한다."
        case .hapsyo: return "모든 대사를 합쇼체(-습니다)로 통일한다."
        }
    }
}

/// 호칭(さん, くん, 先輩 등) 처리 방식.
public enum HonorificStyle: String, Codable, CaseIterable, Sendable {
    case keep     // 음차 보존: 다나카 씨 → "다나카 상"
    case korean   // 한국어 호칭으로 변환

    public var label: String {
        switch self {
        case .keep: return "일본식 호칭 유지(상, 군, 짱, 선배)"
        case .korean: return "한국어 호칭으로 바꾸기(씨, 님)"
        }
    }

    var instruction: String {
        switch self {
        case .keep: return "호칭은 음차해 보존한다: さん→상, くん→군, ちゃん→짱, 様→사마, 先輩→선배, 先生→선생님."
        case .korean: return "호칭은 한국어 관습으로 바꾼다: さん→씨, 様→님, 先輩→선배, 先生→선생님. くん·ちゃん은 친밀한 사이면 생략한다."
        }
    }
}

/// 원어 표기를 한국어 표기로 고정하는 용어집. 인물 이름과 작품 고유 명칭이 대상이다.
public struct Glossary: Codable, Hashable, Sendable {
    public struct Entry: Codable, Hashable, Sendable, Identifiable {
        public var source: String
        public var target: String
        public var id: String { source }
        public init(source: String, target: String) {
            self.source = source
            self.target = target
        }
    }

    public var entries: [Entry]

    public init(entries: [Entry] = []) {
        self.entries = entries
    }

    public var isEmpty: Bool { entries.isEmpty }

    /// "田中=다나카" 형식의 글을 읽는다. 구분자는 =, 탭, →, 쉼표를 받는다. #으로 시작하는 줄은 무시한다.
    public init(text: String) {
        var parsed: [Entry] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            for separator in ["=>", "→", "=", "\t", ","] {
                let parts = line.components(separatedBy: separator)
                guard parts.count >= 2 else { continue }
                let source = parts[0].trimmingCharacters(in: .whitespaces)
                let target = parts[1...].joined(separator: separator).trimmingCharacters(in: .whitespaces)
                if !source.isEmpty, !target.isEmpty {
                    parsed.append(Entry(source: source, target: target))
                }
                break
            }
        }
        entries = parsed
    }

    public var text: String {
        entries.map { "\($0.source)=\($0.target)" }.joined(separator: "\n")
    }

    /// 이 문장에 등장하는 용어만 고른다.
    public func matches(in source: String) -> [Entry] {
        entries.filter { source.contains($0.source) }
    }

    /// 지시를 따르지 못하는 번역기를 위해, 원문 속 용어를 미리 한국어 표기로 바꿔 둔다.
    /// 긴 용어부터 바꿔야 짧은 용어가 긴 용어의 일부를 망가뜨리지 않는다.
    public func substitute(in source: String) -> String {
        entries.sorted { $0.source.count > $1.source.count }.reduce(source) { text, entry in
            text.replacingOccurrences(of: entry.source, with: entry.target)
        }
    }

    /// 인식 엔진에 넘길 힌트(원어 표기 목록).
    public var recognitionHint: String {
        entries.map(\.source).joined(separator: "、")
    }
}

public struct TranslationOptions: Codable, Hashable, Sendable {
    public var tone: Tone
    public var honorifics: HonorificStyle
    public var glossary: Glossary
    /// 인물별 말투 등 자유 형식 메모. 예: "하루카는 모두에게 반말, 점장에게만 존댓말"
    public var styleNotes: String
    /// 자막용으로 간결하게 옮기도록 지시한다.
    public var concise: Bool
    /// 작품에 나오는 고유명사(일본어 표기). 음성 인식이 잘못 받아쓴 이름을 번역기가 바로잡는 데 쓴다.
    public var sourceHints: String = ""

    public init(
        tone: Tone = .follow, honorifics: HonorificStyle = .keep, glossary: Glossary = Glossary(),
        styleNotes: String = "", concise: Bool = true
    ) {
        self.tone = tone
        self.honorifics = honorifics
        self.glossary = glossary
        self.styleNotes = styleNotes
        self.concise = concise
    }

    /// 번역 결과 캐시를 구분하는 키. 옵션이 바뀌면 다시 번역해야 한다.
    public var cacheKey: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = (try? encoder.encode(self)) ?? Data()
        return Fingerprint.hex(of: data, length: 12)
    }
}
