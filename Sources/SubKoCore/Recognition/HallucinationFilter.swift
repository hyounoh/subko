import Foundation

/// 무음·음악 구간에서 인식 모델이 지어내는 대사를 걸러낸다.
/// 음성 활동(에너지)과 반복 패턴, 알려진 환각 문구를 함께 본다.
public enum HallucinationFilter {
    public struct Options: Sendable {
        /// 이 RMS 아래면 사실상 무음으로 본다(약 -46dBFS).
        public var silenceRMS: Double = 0.005
        public var noSpeechProbability: Double = 0.6
        public var lowLogProb: Double = -1.0
        public var compressionRatio: Double = 2.4
        /// 같은 문구가 이 횟수 이상 연달아 나오면 첫 번째만 남긴다.
        public var maxConsecutiveRepeats: Int = 2
        /// 이 길이 이상인 세그먼트가 초당 이 글자 수보다 느리면 지어낸 대사로 본다.
        public var slowSegmentDuration: Double = 6
        public var minCharactersPerSecond: Double = 1.0
        /// 알려진 환각 문구는 이보다 느리게 말한 것으로 나오면 버린다.
        public var knownPhraseMinRate: Double = 4.0
        public init() {}
    }

    /// Whisper가 일본어 무음 구간에서 자주 만들어내는 문구(구두점 제거 후 비교).
    static let knownPhrases: Set<String> = [
        "ご視聴ありがとうございました", "ご視聴ありがとうございます", "ご清聴ありがとうございました",
        "チャンネル登録お願いします", "チャンネル登録よろしくお願いします", "チャンネル登録をお願いいたします",
        "最後までご視聴いただきありがとうございます", "最後までご視聴頂きありがとうございました",
        "おやすみなさい", "字幕視聴ありがとうございました", "次回予告", "ありがとうございました",
        "字幕作成者", "提供", "エンディング", "音楽",
    ]

    public static func normalize(_ text: String) -> String {
        String(text.unicodeScalars.filter { scalar in
            !CharacterSet.whitespacesAndNewlines.contains(scalar)
                && !CharacterSet.punctuationCharacters.contains(scalar)
                && !CharacterSet.symbols.contains(scalar)
        })
    }

    /// 짧은 조각이 줄줄이 되풀이되는지 검사한다. 예: 「はいはいはいはいはいはい」
    public static func hasLoop(_ text: String) -> Bool {
        let characters = Array(normalize(text))
        guard characters.count >= 12 else { return false }
        for unit in 1...min(10, characters.count / 4) {
            var repeats = 1
            var index = unit
            while index + unit <= characters.count {
                if Array(characters[index..<(index + unit)]) == Array(characters[(index - unit)..<index]) {
                    repeats += 1
                    if repeats * unit >= max(12, unit * 4) { return true }
                } else {
                    repeats = 1
                }
                index += unit
            }
        }
        return false
    }

    /// - Parameter energy: 구간(시작, 끝 초)의 RMS를 돌려주는 함수. 알 수 없으면 nil.
    public static func filter(
        _ segments: [Segment], options: Options = Options(),
        energy: (Double, Double) -> Double? = { _, _ in nil }
    ) -> [Segment] {
        var kept: [Segment] = []
        var lastNormalized = ""
        var repeatCount = 0
        for segment in segments {
            let normalized = normalize(segment.text)
            guard !normalized.isEmpty else { continue }
            let rms = energy(segment.start, segment.end)
            let silent = rms.map { $0 < options.silenceRMS } ?? false
            if silent { continue }
            if segment.noSpeechProb > options.noSpeechProbability && segment.avgLogProb < options.lowLogProb { continue }
            if segment.compressionRatio > options.compressionRatio || hasLoop(segment.text) { continue }
            // 음악 위에서 지어낸 대사는 글자 수에 비해 시간이 지나치게 길다(실제 일본어는 초당 7자 안팎).
            let duration = segment.end - segment.start
            let rate = duration > 0 ? Double(normalized.count) / duration : .infinity
            if duration >= options.slowSegmentDuration, rate < options.minCharactersPerSecond { continue }
            if knownPhrases.contains(normalized) {
                // 실제 대사일 수도 있으므로, 소리가 약하거나 모델 스스로 자신이 없거나 말이 비정상적으로 느릴 때만 버린다.
                let quiet = rms.map { $0 < options.silenceRMS * 4 } ?? false
                if quiet || segment.noSpeechProb > 0.3 || segment.avgLogProb < -0.7 || rate < options.knownPhraseMinRate { continue }
            }
            if normalized == lastNormalized {
                repeatCount += 1
                if repeatCount >= options.maxConsecutiveRepeats { continue }
            } else {
                lastNormalized = normalized
                repeatCount = 0
            }
            kept.append(segment)
        }
        return kept
    }
}
