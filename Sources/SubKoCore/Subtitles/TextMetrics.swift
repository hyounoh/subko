import Foundation

/// 자막 길이를 재는 기준. 한글·한자·가나 등 전각 문자는 1, 영문·숫자·공백 등 반각 문자는 0.5로 센다.
public enum TextMetrics {
    public static func isWide(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x1100...0x11FF, 0x2E80...0x303E, 0x3041...0x33FF, 0x3400...0x4DBF,
             0x4E00...0x9FFF, 0xA960...0xA97F, 0xAC00...0xD7FF, 0xF900...0xFAFF,
             0xFE30...0xFE4F, 0xFF00...0xFF60, 0xFFE0...0xFFE6, 0x20000...0x3FFFD:
            return true
        default:
            return false
        }
    }

    /// 화면에서 차지하는 폭. 줄 길이 규칙에 쓴다.
    public static func width(_ text: String) -> Double {
        text.unicodeScalars.reduce(0) { $0 + (isWide($1) ? 1 : 0.5) }
    }

    /// 읽어야 하는 분량. 공백과 줄바꿈은 세지 않는다. 읽기 속도 규칙에 쓴다.
    public static func readingUnits(_ text: String) -> Double {
        text.unicodeScalars.reduce(0) { total, scalar in
            if CharacterSet.whitespacesAndNewlines.contains(scalar) { return total }
            return total + (isWide(scalar) ? 1 : 0.5)
        }
    }

    public static func charactersPerSecond(_ text: String, duration: Double) -> Double {
        guard duration > 0 else { return .infinity }
        return readingUnits(text) / duration
    }

    static let breakFriendlyEndings: Set<Character> = [",", ".", "?", "!", "…", "、", "。", "，", "？", "！", "~", ":", ";", "」", "』", ")"]

    public static func endsWithBreakPunctuation(_ token: String) -> Bool {
        guard let last = token.last else { return false }
        return breakFriendlyEndings.contains(last)
    }

    /// 토큰 열을 폭이 고르게 n개로 나눈다. 구두점 뒤에서 끊는 쪽을 선호하고 토큰 중간은 끊지 않는다.
    public static func splitBalanced(_ tokens: [String], parts: Int, joiner: String) -> [[String]] {
        let parts = max(1, min(parts, tokens.count))
        guard parts > 1 else { return tokens.isEmpty ? [] : [tokens] }
        let joinWidth = width(joiner)
        let widths = tokens.map { width($0) }
        let total = widths.reduce(0, +) + joinWidth * Double(tokens.count - 1)
        var result: [[String]] = []
        var startIndex = 0
        var consumed = 0.0
        for part in 0..<(parts - 1) {
            let target = total * Double(part + 1) / Double(parts)
            let remainingParts = parts - part - 1
            let lastAllowed = tokens.count - remainingParts // 끊는 위치(다음 파트 시작 인덱스)의 최댓값
            var bestIndex = startIndex + 1
            var bestScore = -Double.infinity
            var running = consumed
            for index in startIndex..<lastAllowed {
                running += widths[index] + (index > startIndex || part > 0 ? joinWidth : 0)
                let breakAfter = index + 1
                guard breakAfter <= lastAllowed else { break }
                var score = -abs(running - target)
                if endsWithBreakPunctuation(tokens[index]) { score += max(2, total * 0.15) }
                if score > bestScore {
                    bestScore = score
                    bestIndex = breakAfter
                }
            }
            result.append(Array(tokens[startIndex..<bestIndex]))
            consumed = widths[..<bestIndex].reduce(0, +) + joinWidth * Double(bestIndex - 1)
            startIndex = bestIndex
        }
        result.append(Array(tokens[startIndex...]))
        return result
    }
}
