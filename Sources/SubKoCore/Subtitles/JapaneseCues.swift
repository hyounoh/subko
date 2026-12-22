import Foundation
import NaturalLanguage

/// 원어(일본어) 자막을 만든다. 문절 경계에서만 끊어 조사·활용 어미가 잘리지 않게 한다.
public enum JapaneseCues {
    public static func buildCues(from sentences: [Sentence], rules: SubtitleRules = .japanese) -> [Cue] {
        var cues: [Cue] = []
        for sentence in sentences.sorted(by: { $0.start < $1.start }) {
            let text = sentence.source.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let units = bunsetsu(text)
            let width = TextMetrics.width(text)
            var parts = max(1, Int((width / rules.capacity).rounded(.up)))
            var groups = TextMetrics.splitBalanced(units, parts: parts, joiner: "")
            while groups.contains(where: { TextMetrics.width($0.joined()) > rules.capacity }), parts < units.count {
                parts += 1
                groups = TextMetrics.splitBalanced(units, parts: parts, joiner: "")
            }
            let timeline = Timeline(sentence: sentence)
            var offset = 0
            for (index, group) in groups.enumerated() {
                let length = group.joined().count
                let start = index == 0 ? sentence.start : timeline.time(atCharacter: offset)
                let end = index == groups.count - 1 ? sentence.end : timeline.time(atCharacter: offset + length)
                offset += length
                let lineCount = min(rules.maxLines, max(1, Int((TextMetrics.width(group.joined()) / rules.lineLength).rounded(.up))))
                let lines = TextMetrics.splitBalanced(group, parts: lineCount, joiner: "").map { $0.joined() }
                cues.append(Cue(start: start, end: max(end, start + 0.05), lines: lines, sentenceIDs: [sentence.id]))
            }
        }
        return KoreanReflow.fitTiming(cues, rules: rules)
    }

    /// 문절(의미 단위) 근사 분할. 내용어 뒤에 따라붙는 히라가나 기능어와 구두점을 앞 단위에 붙인다.
    public static func bunsetsu(_ text: String) -> [String] {
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.setLanguage(.japanese)
        tokenizer.string = text
        var tokens: [String] = []
        var cursor = text.startIndex
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            // 토크나이저가 건너뛴 구두점·공백을 앞 토큰에 붙인다.
            if cursor < range.lowerBound {
                let skipped = String(text[cursor..<range.lowerBound])
                if tokens.isEmpty { tokens.append(skipped) } else { tokens[tokens.count - 1] += skipped }
            }
            tokens.append(String(text[range]))
            cursor = range.upperBound
            return true
        }
        if cursor < text.endIndex {
            let tail = String(text[cursor...])
            if tokens.isEmpty { tokens.append(tail) } else { tokens[tokens.count - 1] += tail }
        }
        var units: [String] = []
        for token in tokens {
            guard let previous = units.last, let first = token.unicodeScalars.first, let previousLast = previous.unicodeScalars.last else {
                units.append(token)
                continue
            }
            // 새 문절은 "기능어(히라가나)·구두점으로 끝난 뒤에 내용어가 시작될 때"만 연다.
            let startsContent = !isHiragana(first) && !isAttaching(first)
            let previousClosed = isHiragana(previousLast) || isClosing(previousLast)
            if startsContent && previousClosed {
                units.append(token)
            } else {
                units[units.count - 1] += token
            }
        }
        return units
    }

    static func isHiragana(_ scalar: Unicode.Scalar) -> Bool { (0x3041...0x309F).contains(scalar.value) }

    /// 앞 단위에 붙어야 하는 문자(장음, 닫는 괄호, 구두점 등).
    static func isAttaching(_ scalar: Unicode.Scalar) -> Bool {
        "ー。、！？!?…」』）)♪".unicodeScalars.contains(scalar) || CharacterSet.whitespaces.contains(scalar)
    }

    static func isClosing(_ scalar: Unicode.Scalar) -> Bool {
        "。、！？!?…」』）) ".unicodeScalars.contains(scalar)
    }

    /// 문장 안의 글자 위치를 재생 시각으로 바꾼다. 단어 타임스탬프가 없으면 길이에 비례해 나눈다.
    struct Timeline {
        private var points: [(offset: Int, start: Double, end: Double, length: Int)] = []
        private let sentence: Sentence
        private let totalLength: Int

        init(sentence: Sentence) {
            self.sentence = sentence
            var offset = 0
            for word in sentence.words {
                let length = word.text.trimmingCharacters(in: .whitespacesAndNewlines).count
                guard length > 0 else { continue }
                points.append((offset, word.start, word.end, length))
                offset += length
            }
            totalLength = max(1, sentence.source.trimmingCharacters(in: .whitespacesAndNewlines).count)
        }

        func time(atCharacter index: Int) -> Double {
            guard !points.isEmpty else {
                return sentence.start + sentence.duration * Double(index) / Double(totalLength)
            }
            for point in points where index < point.offset + point.length {
                let fraction = Double(max(0, index - point.offset)) / Double(point.length)
                return point.start + (point.end - point.start) * fraction
            }
            return points.last?.end ?? sentence.end
        }
    }
}
