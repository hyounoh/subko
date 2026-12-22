import Foundation

/// SRT·WebVTT 읽기와 쓰기. 인코딩은 UTF-8로 고정한다.
public enum SubtitleFile {
    // MARK: 타임코드

    /// 다루는 가장 큰 시각(100시간). 이보다 큰 값은 읽을 때 버리고, 쓸 때 여기에 맞춘다.
    public static let maxSeconds: Double = 360_000

    public static func timecode(_ seconds: Double, separator: Character = ",") -> String {
        let clamped = seconds.isNaN ? 0 : min(max(0, seconds), maxSeconds)
        let totalMillis = Int((clamped * 1000).rounded())
        let ms = totalMillis % 1000
        let s = (totalMillis / 1000) % 60
        let m = (totalMillis / 60_000) % 60
        let h = totalMillis / 3_600_000
        return String(format: "%02d:%02d:%02d%@%03d", h, m, s, String(separator), ms)
    }

    public static func parseTimecode(_ raw: String) -> Double? {
        let cleaned = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        let parts = cleaned.split(separator: ":")
        guard parts.count == 2 || parts.count == 3 else { return nil }
        var total = 0.0
        for part in parts {
            guard isPlainNumber(part), let value = Double(part) else { return nil }
            total = total * 60 + value
        }
        guard total <= maxSeconds else { return nil }
        return total
    }

    /// ASCII 숫자와 소수점 하나만 받는다. `Double`이 받아 주는 inf, nan, 지수, 부호, 16진수를 막는다.
    private static func isPlainNumber(_ part: Substring) -> Bool {
        let pieces = part.split(separator: ".", omittingEmptySubsequences: false)
        guard pieces.count == 1 || pieces.count == 2 else { return false }
        return pieces.allSatisfy { piece in
            !piece.isEmpty && piece.utf8.allSatisfy { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }
        }
    }

    // MARK: 쓰기

    public static func srt(from cues: [Cue]) -> String {
        var out = ""
        for (index, cue) in cues.enumerated() {
            out += "\(index + 1)\n"
            out += "\(timecode(cue.start)) --> \(timecode(cue.end))\n"
            out += cue.text + "\n\n"
        }
        return out
    }

    public static func vtt(from cues: [Cue]) -> String {
        var out = "WEBVTT\n\n"
        for cue in cues {
            out += "\(timecode(cue.start, separator: ".")) --> \(timecode(cue.end, separator: "."))\n"
            out += cue.text + "\n\n"
        }
        return out
    }

    // MARK: 읽기

    /// SRT와 WebVTT를 모두 받아들이는 관대한 파서. 태그(<i>, {\an8})는 제거한다.
    public static func parse(_ content: String) -> [Cue] {
        let normalized = content
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var cues: [Cue] = []
        let blocks = normalized.components(separatedBy: "\n\n")
        for block in blocks {
            let lines = block.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            guard let timingIndex = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let timing = lines[timingIndex].components(separatedBy: "-->")
            guard timing.count == 2,
                  let start = parseTimecode(timing[0]),
                  // VTT는 종료 시각 뒤에 위치 지정이 붙을 수 있다.
                  let endToken = timing[1].trimmingCharacters(in: .whitespaces).split(separator: " ").first,
                  let end = parseTimecode(String(endToken))
            else { continue }
            let textLines = lines[(timingIndex + 1)...]
                .map(stripTags)
                .map { $0.withoutControlCharacters.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            guard !textLines.isEmpty else { continue }
            cues.append(Cue(start: start, end: end, lines: Array(textLines)))
        }
        return cues.sorted { $0.start < $1.start }
    }

    static func stripTags(_ line: String) -> String {
        var result = line
        for pattern in ["<[^>]+>", "\\{\\\\[^}]*\\}"] {
            result = result.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        return result
    }

    /// 파일을 UTF-8 우선으로 읽고, 실패하면 일본어 자막에서 흔한 Shift-JIS·EUC-JP·UTF-16을 시도한다.
    public static func read(url: URL) throws -> [Cue] {
        let data = try Data(contentsOf: url)
        let encodings: [String.Encoding] = [.utf8, .utf16, .shiftJIS, .japaneseEUC]
        for encoding in encodings {
            if let text = String(data: data, encoding: encoding) {
                let cues = parse(text)
                if !cues.isEmpty { return cues }
            }
        }
        return []
    }

    public static func write(_ text: String, to url: URL) throws {
        try text.data(using: .utf8)!.write(to: url, options: .atomic)
    }

    // MARK: 변환

    /// 전체 싱크를 밀리초 단위로 일괄 이동한다. 0초 아래로 내려가는 큐는 0에 맞춘다.
    public static func shifted(_ cues: [Cue], byMilliseconds ms: Int) -> [Cue] {
        let delta = Double(ms) / 1000
        return cues.compactMap { cue in
            let end = cue.end + delta
            guard end > 0 else { return nil }
            var copy = cue
            copy.start = max(0, cue.start + delta)
            copy.end = end
            return copy
        }
    }

    /// 원어 위에 한국어를 얹은 이중 자막. 한 문장이 여러 큐로 나뉘면 원문도 문절 단위로 같은 수만큼 나눈다.
    public static func dual(korean: [Cue], sentences: [Sentence]) -> [Cue] {
        let byID = Dictionary(sentences.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // 문장 하나에서만 나온 큐가 몇 개인지 센다.
        var cueCounts: [Int: Int] = [:]
        for cue in korean where cue.sentenceIDs.count == 1 {
            cueCounts[cue.sentenceIDs[0], default: 0] += 1
        }
        var parts: [Int: [String]] = [:]
        var used: [Int: Int] = [:]
        return korean.map { cue in
            var source = ""
            if cue.sentenceIDs.count == 1, let id = cue.sentenceIDs.first, let count = cueCounts[id], count > 1,
               let sentence = byID[id] {
                if parts[id] == nil {
                    let units = JapaneseCues.bunsetsu(sentence.source)
                    let groups = TextMetrics.splitBalanced(units, parts: count, joiner: "").map { $0.joined() }
                    // 문절이 모자라 덜 나뉘면 남는 큐에는 원문을 비워 둔다.
                    parts[id] = groups + [String](repeating: "", count: max(0, count - groups.count))
                }
                let index = used[id, default: 0]
                used[id] = index + 1
                source = parts[id]?[index] ?? ""
            } else {
                source = cue.sentenceIDs.compactMap { byID[$0]?.source }.joined(separator: " ")
            }
            guard !source.isEmpty else { return cue }
            return Cue(start: cue.start, end: cue.end, lines: [source] + cue.lines, sentenceIDs: cue.sentenceIDs)
        }
    }
}
