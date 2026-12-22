import XCTest
@testable import SubKoCore

final class ReflowTests: XCTestCase {
    let rules = SubtitleRules.standard

    func testWidthCountsHangulAsOneAndASCIIAsHalf() {
        XCTAssertEqual(TextMetrics.width("가나다"), 3)
        XCTAssertEqual(TextMetrics.width("abc "), 2)
        XCTAssertEqual(TextMetrics.readingUnits("가 나\n다"), 3)
    }

    func testShortSentenceBecomesSingleLineCue() {
        let cues = KoreanReflow.buildCues(from: [Sentence(id: 0, start: 1, end: 3, source: "", translation: "안녕하세요")], rules: rules)
        XCTAssertEqual(cues.count, 1)
        XCTAssertEqual(cues[0].lines, ["안녕하세요"])
        XCTAssertEqual(cues[0].sentenceIDs, [0])
    }

    func testLongLineWrapsIntoTwoBalancedLinesAtWordBoundary() {
        let text = "오늘은 날씨가 정말 좋아서 다 같이 공원에 산책하러 가기로 했어요"
        let cues = KoreanReflow.buildCues(from: [Sentence(id: 0, start: 0, end: 5, source: "", translation: text)], rules: rules)
        XCTAssertEqual(cues.count, 1)
        XCTAssertEqual(cues[0].lines.count, 2)
        XCTAssertEqual(cues[0].lines.joined(separator: " "), text, "어절이 잘리거나 사라지면 안 된다")
        for line in cues[0].lines {
            XCTAssertLessThanOrEqual(TextMetrics.width(line), rules.lineLength)
        }
    }

    func testEveryLineStaysWithinLimitEvenWhenWordBoundariesAreAwkward() {
        // 전체 폭은 두 줄 분량에 가깝지만, 어절 경계 때문에 18자씩 두 줄로는 나눌 수 없는 문장.
        let text = "처음에는 두근거리지만, 곧 익숙해지니까, 하루카, 너무 위협하지 마세요."
        let cues = KoreanReflow.buildCues(from: [Sentence(id: 0, start: 0, end: 6, source: "", translation: text)], rules: rules)
        XCTAssertEqual(cues.flatMap(\.lines).joined(separator: " "), text)
        for line in cues.flatMap(\.lines) {
            XCTAssertLessThanOrEqual(TextMetrics.width(line), rules.lineLength)
        }
        let balanced = KoreanReflow.wrap("그럼, 우선 테이블을 닦고, 그 다음에 물 준비를 부탁해", rules: rules)
        XCTAssertTrue(balanced.allSatisfy { TextMetrics.width($0) <= rules.lineLength })
    }

    func testVeryLongSentenceSplitsIntoSeveralCuesWithinCapacity() {
        let text = "어제 회사에서 돌아오는 길에 우연히 옛 친구를 만났는데, 그 친구가 다음 달에 결혼한다고 해서 정말 깜짝 놀랐고, 축하 선물로 무엇을 사야 할지 한참 고민했어요"
        let cues = KoreanReflow.buildCues(from: [Sentence(id: 3, start: 10, end: 22, source: "", translation: text)], rules: rules)
        XCTAssertGreaterThan(cues.count, 1)
        XCTAssertEqual(cues.flatMap(\.lines).joined(separator: " "), text)
        for cue in cues {
            XCTAssertLessThanOrEqual(cue.lines.count, rules.maxLines)
            XCTAssertLessThanOrEqual(TextMetrics.width(cue.lines.joined(separator: " ")), rules.capacity)
            XCTAssertEqual(cue.sentenceIDs, [3])
        }
        XCTAssertEqual(cues.first!.start, 10, accuracy: 0.001)
        XCTAssertLessThanOrEqual(cues.last!.end, 22.001)
    }

    func testSplitPrefersPunctuation() {
        let groups = TextMetrics.splitBalanced(["그건", "아니야,", "내가", "말한", "건", "그게", "아니라고"], parts: 2, joiner: " ")
        XCTAssertEqual(groups.first?.last, "아니야,")
    }

    func testCuesNeverOverlapAndKeepMinimumGap() {
        let sentences = (0..<6).map { index in
            Sentence(id: index, start: Double(index) * 1.2, end: Double(index) * 1.2 + 1.2, source: "", translation: "이건 꽤 긴 문장이라서 읽는 데 시간이 걸려요")
        }
        let cues = KoreanReflow.buildCues(from: sentences, rules: rules)
        for (previous, next) in zip(cues, cues.dropFirst()) {
            XCTAssertGreaterThanOrEqual(next.start - previous.end, rules.minGap - 0.0001)
        }
    }

    func testShortCueIsExtendedToMinimumDurationWhenThereIsRoom() {
        let cues = KoreanReflow.buildCues(from: [
            Sentence(id: 0, start: 0, end: 0.3, source: "", translation: "네"),
            Sentence(id: 1, start: 5, end: 7, source: "", translation: "알겠습니다"),
        ], rules: rules)
        XCTAssertEqual(cues.count, 2)
        XCTAssertEqual(cues[0].duration, rules.minDuration, accuracy: 0.001)
    }

    func testAdjacentShortCuesMergeWhenTheyFit() {
        let cues = KoreanReflow.buildCues(from: [
            Sentence(id: 0, start: 0, end: 0.4, source: "", translation: "어?"),
            Sentence(id: 1, start: 0.45, end: 1.6, source: "", translation: "뭐라고 했어?"),
        ], rules: rules)
        XCTAssertEqual(cues.count, 1)
        XCTAssertEqual(cues[0].lines.joined(separator: " "), "어? 뭐라고 했어?")
        XCTAssertEqual(cues[0].sentenceIDs, [0, 1])
    }

    func testDurationExtendsForReadingSpeedButNotPastNextCue() {
        let text = "이 문장은 서른 자가 넘어서 이 초로는 읽기 어렵습니다 정말로요"
        let cues = KoreanReflow.buildCues(from: [
            Sentence(id: 0, start: 0, end: 1, source: "", translation: text),
            Sentence(id: 1, start: 10, end: 12, source: "", translation: "다음"),
        ], rules: rules)
        let needed = TextMetrics.readingUnits(text) / rules.charactersPerSecond
        XCTAssertEqual(cues[0].duration, needed, accuracy: 0.01)
        let tight = KoreanReflow.buildCues(from: [
            Sentence(id: 0, start: 0, end: 1, source: "", translation: text),
            Sentence(id: 1, start: 1.2, end: 3, source: "", translation: "다음 대사입니다 여러분"),
        ], rules: rules)
        XCTAssertLessThanOrEqual(tight[0].end, 1.2 - rules.minGap + 0.0001)
    }

    func testOverlongCueIsCappedAtMaxDuration() {
        let cues = KoreanReflow.buildCues(from: [Sentence(id: 0, start: 0, end: 30, source: "", translation: "음...")], rules: rules)
        XCTAssertLessThanOrEqual(cues[0].duration, rules.maxDuration + 0.001)
    }

    func testEmptyTranslationsAreSkipped() {
        XCTAssertTrue(KoreanReflow.buildCues(from: [Sentence(id: 0, start: 0, end: 1, source: "あ", translation: "  ")], rules: rules).isEmpty)
    }

    func testStrictPresetProducesShorterLines() {
        let text = "오늘은 날씨가 정말 좋아서 다 같이 공원에 가기로 했어요"
        let cues = KoreanReflow.buildCues(from: [Sentence(id: 0, start: 0, end: 6, source: "", translation: text)], rules: .strict)
        for line in cues.flatMap(\.lines) {
            XCTAssertLessThanOrEqual(TextMetrics.width(line), 16)
        }
    }

    func testQualityCheckFlagsSpeedLengthAndEmpty() {
        let cues = [
            Cue(start: 0, end: 1, lines: ["이 자막은 일 초 안에 읽기에는 너무 길어요 정말"]),
            Cue(start: 2, end: 5, lines: ["적당한 자막"]),
            Cue(start: 6, end: 7, lines: [" "]),
        ]
        let report = QualityCheck.evaluate(cues, rules: rules)
        XCTAssertTrue(report.issues.contains { $0.cueIndex == 0 && $0.flag == .readingSpeed })
        XCTAssertTrue(report.issues.contains { $0.cueIndex == 0 && $0.flag == .lineTooLong })
        XCTAssertTrue(report.issues.contains { $0.cueIndex == 2 && $0.flag == .empty })
        XCTAssertFalse(report.issues.contains { $0.cueIndex == 1 })
        XCTAssertEqual(report.readingSpeedCompliance, 2.0 / 3.0, accuracy: 0.001)
    }

    func testJapaneseBunsetsuKeepsParticlesAttached() {
        let units = JapaneseCues.bunsetsu("私は昨日、友達と映画を見ました。")
        XCTAssertEqual(units.joined(), "私は昨日、友達と映画を見ました。")
        for unit in units {
            let first = unit.unicodeScalars.first!
            XCTAssertFalse("はをとがにでも、。".unicodeScalars.contains(first), "조사·구두점으로 시작하는 단위가 있으면 안 된다: \(unit)")
        }
        XCTAssertGreaterThan(units.count, 2)
    }

    func testJapaneseCuesRespectLineLengthAndUseWordTimes() {
        let text = "私は昨日、友達と一緒に新宿の映画館で新しい映画を見てからご飯を食べました。"
        let characters = Array(text)
        let words = characters.enumerated().map { Word(text: String($1), start: Double($0) * 0.2, end: Double($0 + 1) * 0.2) }
        let sentence = Sentence(id: 0, start: 0, end: Double(characters.count) * 0.2, source: text, words: words)
        let cues = JapaneseCues.buildCues(from: [sentence])
        XCTAssertGreaterThan(cues.count, 1)
        XCTAssertEqual(cues.flatMap(\.lines).joined(), text)
        for cue in cues {
            XCTAssertLessThanOrEqual(cue.lines.count, 2)
        }
        // 두 번째 큐는 첫 큐의 글자 수만큼 지난 시각에서 시작한다.
        let firstLength = cues[0].lines.joined().count
        XCTAssertEqual(cues[1].start, Double(firstLength) * 0.2, accuracy: 0.11)
    }
}
