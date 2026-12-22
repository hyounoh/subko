import Foundation

/// 자막 가독성 규칙(PRD 8장). 설정에서 조절할 수 있다.
public struct SubtitleRules: Codable, Hashable, Sendable {
    public var maxLines: Int
    public var lineLength: Double
    public var charactersPerSecond: Double
    public var minDuration: Double
    public var maxDuration: Double
    public var minGap: Double

    public init(
        maxLines: Int = 2, lineLength: Double = 18, charactersPerSecond: Double = 15,
        minDuration: Double = 1.0, maxDuration: Double = 7.0, minGap: Double = 0.08
    ) {
        self.maxLines = maxLines
        self.lineLength = lineLength
        self.charactersPerSecond = charactersPerSecond
        self.minDuration = minDuration
        self.maxDuration = maxDuration
        self.minGap = minGap
    }

    /// 개인 시청용 기본값.
    public static let standard = SubtitleRules()
    /// Netflix 한국어 가이드에 맞춘 엄격 프리셋.
    public static let strict = SubtitleRules(lineLength: 16, charactersPerSecond: 12)
    /// 일본어 원어 자막 기준(한 줄 13자, 초당 4자).
    public static let japanese = SubtitleRules(lineLength: 13, charactersPerSecond: 4)

    var capacity: Double { lineLength * Double(maxLines) }
}

/// 번역된 문장을 한국어 읽기 규칙에 맞는 큐로 다시 짠다.
/// 일본어 큐를 1:1로 옮기지 않고, 길이에 따라 나누고 합친다.
public enum KoreanReflow {
    public static func buildCues(from sentences: [Sentence], rules: SubtitleRules = .standard) -> [Cue] {
        var cues: [Cue] = []
        for sentence in sentences.sorted(by: { $0.start < $1.start }) {
            let text = normalize(sentence.translation)
            guard !text.isEmpty else { continue }
            cues.append(contentsOf: split(text: text, start: sentence.start, end: sentence.end, id: sentence.id, rules: rules))
        }
        cues = mergeShort(cues, rules: rules)
        cues = fitTiming(cues, rules: rules)
        return cues.map { cue in
            var copy = cue
            copy.lines = wrap(cue.lines.joined(separator: " "), rules: rules)
            return copy
        }
    }

    static func normalize(_ text: String) -> String {
        text.replacingOccurrences(of: "\n", with: " ")
            .split(separator: " ", omittingEmptySubsequences: true)
            .joined(separator: " ")
    }

    /// 한 문장을 필요한 만큼의 큐로 나눈다. 어절 경계에서만 끊으므로 조사·어미 중간이 잘리지 않는다.
    static func split(text: String, start: Double, end: Double, id: Int, rules: SubtitleRules) -> [Cue] {
        let tokens = text.split(separator: " ").map(String.init)
        let width = TextMetrics.width(text)
        let span = end - start
        let duration = span.isFinite ? min(max(0.01, span), SubtitleFile.maxSeconds) : 0.01
        let byWidth = Int((width / rules.capacity).rounded(.up))
        // 길게 이어지는 발화는 읽을 분량이 충분할 때만 시간 기준으로 나눈다.
        let byDuration = TextMetrics.readingUnits(text) >= rules.lineLength
            ? Int((duration / rules.maxDuration).rounded(.up)) : 1
        var parts = max(1, max(byWidth, byDuration))
        var groups = TextMetrics.splitBalanced(tokens, parts: parts, joiner: " ")
        // 구두점 선호 때문에 한쪽이 넘치면 파트를 늘려 다시 나눈다.
        // 전체 폭이 맞아도 어절 경계 때문에 두 줄에 못 담는 경우까지 확인한다.
        func overflows(_ group: [String]) -> Bool {
            let joined = group.joined(separator: " ")
            return TextMetrics.width(joined) > rules.capacity
                || wrap(joined, rules: rules).contains { TextMetrics.width($0) > rules.lineLength }
        }
        while groups.contains(where: overflows), parts < tokens.count {
            parts += 1
            groups = TextMetrics.splitBalanced(tokens, parts: parts, joiner: " ")
        }
        let units = groups.map { max(1, TextMetrics.readingUnits($0.joined(separator: " "))) }
        let totalUnits = units.reduce(0, +)
        var cues: [Cue] = []
        var cursor = start
        for (index, group) in groups.enumerated() {
            let share = duration * units[index] / totalUnits
            let cueEnd = index == groups.count - 1 ? end : cursor + share
            cues.append(Cue(start: cursor, end: cueEnd, lines: [group.joined(separator: " ")], sentenceIDs: [id]))
            cursor = cueEnd
        }
        return cues
    }

    /// 너무 짧은 큐는 바로 뒤 큐와 합칠 수 있으면 합친다.
    static func mergeShort(_ cues: [Cue], rules: SubtitleRules) -> [Cue] {
        var result: [Cue] = []
        var index = 0
        while index < cues.count {
            var current = cues[index]
            while current.duration < rules.minDuration, index + 1 < cues.count {
                let next = cues[index + 1]
                let gap = next.start - current.end
                let combined = current.lines.joined(separator: " ") + " " + next.lines.joined(separator: " ")
                let fits = TextMetrics.width(combined) <= rules.capacity && next.end - current.start <= rules.maxDuration
                // 뒤 큐까지 여유가 있으면 합치지 않고 표시 시간을 늘리는 쪽이 낫다.
                guard gap < rules.minDuration - current.duration, fits else { break }
                current = Cue(
                    start: current.start, end: next.end, lines: [combined],
                    sentenceIDs: current.sentenceIDs + next.sentenceIDs.filter { !current.sentenceIDs.contains($0) }
                )
                index += 1
            }
            result.append(current)
            index += 1
        }
        return result
    }

    /// 표시 시간을 읽기 속도·최소·최대 시간에 맞추고, 큐 사이 간격을 확보한다.
    static func fitTiming(_ cues: [Cue], rules: SubtitleRules) -> [Cue] {
        var result = cues
        for index in result.indices {
            let text = result[index].lines.joined(separator: " ")
            let needed = TextMetrics.readingUnits(text) / rules.charactersPerSecond
            let wanted = min(rules.maxDuration, max(rules.minDuration, needed))
            let limit = index + 1 < result.count ? result[index + 1].start - rules.minGap : .infinity
            var end = result[index].end
            if end - result[index].start < wanted {
                end = result[index].start + wanted
            }
            if end - result[index].start > rules.maxDuration {
                end = result[index].start + max(rules.maxDuration, min(needed, rules.maxDuration))
            }
            end = min(end, limit)
            // 뒤 큐와 겹쳐 간격을 낼 수 없으면 최소한의 양수 길이만 남긴다.
            result[index].end = max(end, result[index].start + 0.05)
        }
        return result
    }

    /// 한 큐의 글을 최대 줄 수 안에서 고르게 줄바꿈한다.
    public static func wrap(_ text: String, rules: SubtitleRules) -> [String] {
        let width = TextMetrics.width(text)
        guard width > rules.lineLength, rules.maxLines > 1 else { return [text] }
        let tokens = text.split(separator: " ").map(String.init)
        guard tokens.count > 1 else { return [text] }
        let lineCount = min(rules.maxLines, max(2, Int((width / rules.lineLength).rounded(.up))))
        let preferred = TextMetrics.splitBalanced(tokens, parts: lineCount, joiner: " ").map { $0.joined(separator: " ") }
        guard lineCount == 2, preferred.contains(where: { TextMetrics.width($0) > rules.lineLength }) else { return preferred }
        // 구두점 뒤에서 끊으려다 한 줄이 기준을 넘으면, 가장 긴 줄이 제일 짧아지는 자리에서 끊는다.
        var best = preferred
        var bestWidth = preferred.map { TextMetrics.width($0) }.max() ?? 0
        for index in 1..<tokens.count {
            let lines = [tokens[..<index].joined(separator: " "), tokens[index...].joined(separator: " ")]
            let longest = lines.map { TextMetrics.width($0) }.max() ?? 0
            if longest < bestWidth {
                best = lines
                bestWidth = longest
            }
        }
        return best
    }
}
