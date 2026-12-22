import Foundation

/// 완성된 큐가 가독성 규칙을 지키는지 검사한다. 검수 화면 표시와 성공 지표 측정에 쓴다.
public struct CueIssue: Hashable, Sendable {
    public var cueIndex: Int
    public var flag: ReviewFlag
    public var detail: String
}

public struct QualityReport: Sendable {
    public var cueCount: Int
    public var issues: [CueIssue]

    /// 읽기 속도 기준 이내인 큐의 비율(성공 지표: 95% 이상).
    public var readingSpeedCompliance: Double {
        guard cueCount > 0 else { return 1 }
        let failing = Set(issues.filter { $0.flag == .readingSpeed }.map(\.cueIndex)).count
        return Double(cueCount - failing) / Double(cueCount)
    }

    public var flaggedCueCount: Int { Set(issues.map(\.cueIndex)).count }
}

public enum QualityCheck {
    public static func evaluate(_ cues: [Cue], rules: SubtitleRules) -> QualityReport {
        var issues: [CueIssue] = []
        for (index, cue) in cues.enumerated() {
            let text = cue.text
            if TextMetrics.readingUnits(text) == 0 {
                issues.append(CueIssue(cueIndex: index, flag: .empty, detail: "내용이 없습니다"))
                continue
            }
            let cps = TextMetrics.charactersPerSecond(text, duration: cue.duration)
            // 반올림 오차로 경계값이 걸리지 않도록 약간의 여유를 둔다.
            if cps > rules.charactersPerSecond + 0.05 {
                issues.append(CueIssue(cueIndex: index, flag: .readingSpeed, detail: String(format: "초당 %.1f자", cps)))
            }
            if cue.lines.count > rules.maxLines || cue.lines.contains(where: { TextMetrics.width($0) > rules.lineLength }) {
                let longest = cue.lines.map { TextMetrics.width($0) }.max() ?? 0
                issues.append(CueIssue(cueIndex: index, flag: .lineTooLong, detail: String(format: "%d줄, 가장 긴 줄 %.0f자", cue.lines.count, longest)))
            }
        }
        return QualityReport(cueCount: cues.count, issues: issues)
    }
}
