import Foundation
import NaturalLanguage

/// 인식 세그먼트를 번역 단위인 문장으로 정리한다.
/// 일본어는 띄어쓰기가 없으므로 구두점, 발화 사이의 쉼, 세그먼트 경계를 문장 경계로 삼는다.
public enum SentenceBuilder {
    public struct Options: Sendable {
        /// 이보다 긴 쉼은 문장 경계로 본다.
        public var pauseThreshold: Double = 0.7
        /// 구두점이 없을 때 세그먼트 경계에서 끊기 위한 최소 글자 수.
        public var softBreakLength: Int = 12
        /// 한 문장이 이 길이를 넘으면 읽점(、)에서도 끊는다.
        public var maxLength: Int = 60
        /// 구두점이 없을 때 반말 문말 표현(よ, ね 등)에서 끊기 위한 최소 글자 수.
        public var weakBreakLength: Int = 24
        /// 이 값보다 평균 확률이 낮으면 검수 우선순위를 높인다.
        public var lowConfidence: Double = 0.55
        public init() {}
    }

    static let terminators: Set<Character> = ["。", "！", "？", "!", "?", "♪"]
    static let softTerminators: Set<Character> = ["、", ",", "，"]

    /// 구두점 없이도 문장이 끝났다고 볼 수 있는 정중체 문말 표현.
    static let strongFinals = [
        "です", "ます", "ました", "でした", "ません", "でしょう", "ましょう", "ください", "なさい",
        "ですね", "ですよ", "ですか", "ですよね", "ますね", "ますよ", "ますか", "ましたね", "ましたよ", "ましたか",
        "でしたね", "でしたか", "ませんか", "ませんよ", "でしょうか", "ましょうか", "くださいね", "くださいよ",
    ]
    /// 반말에서 문장 끝에 자주 오는 표현. 문장 중간에도 나오므로 충분히 길어졌을 때만 끊는다.
    static let weakFinals = ["よ", "ね", "よね", "かな", "だよ", "だね", "じゃない", "じゃん", "のよ", "わよ", "だろ", "だろう", "って", "けど", "から", "ぞ", "さ"]
    /// 문말 표현 바로 뒤에 붙어 문장을 이어 가는 말. 이 말이 뒤따르면 끊지 않는다.
    static let continuations = ["から", "けど", "けれど", "が", "ので", "のに", "し", "と", "って", "ね", "よ", "か", "な", "わ", "の", "ん", "もん", "よね", "かな", "ね。", "よ。"]

    /// 구두점 없이 문장이 끝날 수 있는 위치(전체 글의 UTF-16 오프셋)를 찾는다.
    /// Whisper의 토큰 경계는 단어 경계와 다르므로(예: 「です|よ|ろしく」) 형태소 분석기로 단어를 다시 나눠 판단한다.
    static func sentenceEndCandidates(in text: String) -> (strong: Set<Int>, weak: Set<Int>) {
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.setLanguage(.japanese)
        tokenizer.string = text
        var tokens: [(text: String, end: Int, beforePunctuation: Bool)] = []
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            // 바로 뒤에 구두점이 오면 구두점 규칙이 처리하므로 후보에서 뺀다.
            let followedByPunctuation = range.upperBound < text.endIndex
                && text[range.upperBound].unicodeScalars.allSatisfy { CharacterSet.punctuationCharacters.union(.symbols).contains($0) }
            tokens.append((String(text[range]), NSRange(range, in: text).upperBound, followedByPunctuation))
            return true
        }
        let continuationSet = Set(continuations)
        var strong: Set<Int> = []
        var weak: Set<Int> = []
        var prefix = ""
        for (index, token) in tokens.enumerated() {
            prefix += token.text
            if prefix.count > 12 { prefix = String(prefix.suffix(12)) }
            guard index + 1 < tokens.count, !token.beforePunctuation,
                  !continuationSet.contains(tokens[index + 1].text) else { continue }
            if strongFinals.contains(where: { prefix.hasSuffix($0) }) {
                strong.insert(token.end)
            } else if weakFinals.contains(token.text) || weakFinals.contains(where: { $0.count > 1 && prefix.hasSuffix($0) }) {
                weak.insert(token.end)
            }
        }
        return (strong, weak)
    }

    public static func build(from segments: [Segment], options: Options = Options()) -> [Sentence] {
        // 세그먼트 경계를 기억한 채 단어를 한 줄로 편다. 다음 단어를 미리 봐야 문말 표현을 판단할 수 있다.
        var flat: [(word: Word, startsSegment: Bool)] = []
        for segment in segments.sorted(by: { $0.start < $1.start }) {
            let segmentWords = segment.words.isEmpty ? syntheticWords(for: segment) : segment.words
            for (index, word) in segmentWords.enumerated() {
                flat.append((word, index == 0))
            }
        }

        var sentences: [Sentence] = []
        var words: [Word] = []
        var text = ""

        func flush() {
            let source = text.trimmingCharacters(in: .whitespacesAndNewlines)
            defer {
                words = []
                text = ""
            }
            guard !source.isEmpty, let first = words.first, let last = words.last else { return }
            let mean = words.map(\.probability).reduce(0, +) / Double(words.count)
            var flags: Set<ReviewFlag> = []
            if mean < options.lowConfidence { flags.insert(.lowConfidence) }
            sentences.append(Sentence(
                id: sentences.count, start: first.start, end: max(last.end, first.start + 0.05),
                source: source, words: words, flags: flags
            ))
        }

        let candidates = sentenceEndCandidates(in: flat.map(\.word.text).joined())
        var offset = 0          // 지금까지 읽은 글의 UTF-16 길이
        var sentenceStart = 0   // 현재 문장이 시작한 오프셋

        for entry in flat {
            let word = entry.word
            if let last = words.last {
                let gap = word.start - last.end
                // 쉼이 길거나, 세그먼트가 바뀌는 자리에서 이미 충분히 쌓였으면 끊는다.
                if gap >= options.pauseThreshold || (entry.startsSegment && text.count >= options.softBreakLength) {
                    flush()
                    sentenceStart = offset
                }
            }
            let wordStart = offset
            offset += word.text.utf16.count
            words.append(word)
            text += word.text
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            guard let lastCharacter = trimmed.last else { continue }
            var shouldBreak = terminators.contains(lastCharacter)
                || (softTerminators.contains(lastCharacter) && trimmed.count >= options.maxLength)
                || trimmed.count >= options.maxLength + 20
            if !shouldBreak {
                // 구두점이 빠진 구간: 이 단어 안에서 문말 표현이 끝나면 끊는다.
                for position in (wordStart + 1)...max(offset, wordStart + 1) {
                    let length = position - sentenceStart
                    if (candidates.strong.contains(position) && length >= 5)
                        || (candidates.weak.contains(position) && length >= options.weakBreakLength) {
                        shouldBreak = true
                        break
                    }
                }
            }
            if shouldBreak {
                flush()
                sentenceStart = offset
            }
        }
        flush()
        return sentences
    }

    /// 단어 타임스탬프가 없을 때, 세그먼트 시간을 글자 수에 비례해 나눠 가상의 단어를 만든다.
    static func syntheticWords(for segment: Segment) -> [Word] {
        let characters = Array(segment.text.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !characters.isEmpty else { return [] }
        let step = (segment.end - segment.start) / Double(characters.count)
        let probability = exp(segment.avgLogProb)
        return characters.enumerated().map { index, character in
            Word(
                text: String(character),
                start: segment.start + step * Double(index),
                end: segment.start + step * Double(index + 1),
                probability: probability
            )
        }
    }

    /// 이미 있는 자막 큐를 문장으로 바꾼다. 타임코드를 그대로 쓰므로 싱크가 정확하다.
    public static func build(fromCues cues: [Cue]) -> [Sentence] {
        cues.enumerated().map { index, cue -> Sentence in
            // 일본어는 띄어쓰기가 없으므로 줄을 그대로 이어 붙인다. 화자 표시(-)로 시작하는 줄만 띄운다.
            let source = cue.lines.enumerated().map { offset, line in
                offset > 0 && (line.hasPrefix("-") || line.hasPrefix("－")) ? " " + line : line
            }.joined()
            return Sentence(id: index, start: cue.start, end: cue.end, source: source)
        }
    }
}
