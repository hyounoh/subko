import Foundation

/// 품질 측정 도구. 일본어는 띄어쓰기가 없어 단어 오류율(WER) 대신 문자 오류율(CER)을 쓴다(JA-07).
public enum Metrics {
    /// 비교 전에 공백·구두점·기호를 없애고 전각 영숫자를 반각으로 맞춘다.
    public static func normalizeForCER(_ text: String) -> [Character] {
        let folded = text.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? text
        // 반각으로 바뀐 가나는 다시 전각으로 돌려 표기 차이를 없앤다.
        let kana = folded.applyingTransform(.hiraganaToKatakana, reverse: true) ?? folded
        return Array(kana.lowercased().unicodeScalars.filter { scalar in
            !CharacterSet.whitespacesAndNewlines.contains(scalar)
                && !CharacterSet.punctuationCharacters.contains(scalar)
                && !CharacterSet.symbols.contains(scalar)
        }.map(Character.init))
    }

    public static func editDistance<T: Equatable>(_ lhs: [T], _ rhs: [T]) -> Int {
        guard !lhs.isEmpty else { return rhs.count }
        guard !rhs.isEmpty else { return lhs.count }
        var previous = Array(0...rhs.count)
        var current = [Int](repeating: 0, count: rhs.count + 1)
        for i in 1...lhs.count {
            current[0] = i
            for j in 1...rhs.count {
                let cost = lhs[i - 1] == rhs[j - 1] ? 0 : 1
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + cost)
            }
            swap(&previous, &current)
        }
        return previous[rhs.count]
    }

    /// 문자 오류율 = 편집 거리 ÷ 정답 글자 수.
    public static func characterErrorRate(reference: String, hypothesis: String) -> Double {
        let ref = normalizeForCER(reference)
        let hyp = normalizeForCER(hypothesis)
        guard !ref.isEmpty else { return hyp.isEmpty ? 0 : 1 }
        return Double(editDistance(ref, hyp)) / Double(ref.count)
    }
}
