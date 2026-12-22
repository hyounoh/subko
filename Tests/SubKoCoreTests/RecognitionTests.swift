import XCTest
@testable import SubKoCore

final class RecognitionTests: XCTestCase {
    private func words(_ text: String, from start: Double, step: Double = 0.2, probability: Double = 0.9) -> [Word] {
        Array(text).enumerated().map {
            Word(text: String($1), start: start + Double($0) * step, end: start + Double($0 + 1) * step, probability: probability)
        }
    }

    // MARK: 문장 만들기

    func testSplitsAtSentencePunctuation() {
        let text = "こんにちは。元気ですか？"
        let segment = Segment(start: 0, end: 2.4, text: text, words: words(text, from: 0))
        let sentences = SentenceBuilder.build(from: [segment])
        XCTAssertEqual(sentences.map(\.source), ["こんにちは。", "元気ですか？"])
        XCTAssertEqual(sentences.map(\.id), [0, 1])
        XCTAssertEqual(sentences[1].start, 1.2, accuracy: 0.001)
    }

    func testSplitsAtLongPauseWithoutPunctuation() {
        let first = words("そうですね", from: 0)
        let second = words("行きましょう", from: 3)
        let segment = Segment(start: 0, end: 5, text: "そうですね行きましょう", words: first + second)
        XCTAssertEqual(SentenceBuilder.build(from: [segment]).map(\.source), ["そうですね", "行きましょう"])
    }

    func testMergesShortSegmentsUntilSoftBreakLength() {
        let a = Segment(start: 0, end: 0.6, text: "あの", words: words("あの", from: 0, step: 0.3))
        let b = Segment(start: 0.7, end: 2.5, text: "ちょっと待って", words: words("ちょっと待って", from: 0.7))
        XCTAssertEqual(SentenceBuilder.build(from: [a, b]).map(\.source), ["あのちょっと待って"])
    }

    func testBreaksAtSegmentBoundaryOnceLongEnough() {
        let a = "今日は天気がいいから散歩に行こう"
        let b = "それはいい考えだね"
        let first = Segment(start: 0, end: 3.2, text: a, words: words(a, from: 0))
        let second = Segment(start: 3.3, end: 5.1, text: b, words: words(b, from: 3.3))
        XCTAssertEqual(SentenceBuilder.build(from: [first, second]).map(\.source), [a, b])
    }

    func testSplitsUnpunctuatedPoliteSpeechAtSentenceFinalForms() {
        let text = "こちら今日から入った田中さんですよろしくお願いしますわからないことがあったら聞いてください"
        let segment = Segment(start: 0, end: 9, text: text, words: words(text, from: 0))
        XCTAssertEqual(SentenceBuilder.build(from: [segment]).map(\.source), [
            "こちら今日から入った田中さんです", "よろしくお願いします", "わからないことがあったら聞いてください",
        ])
    }

    func testDoesNotSplitPoliteFormFollowedByConnective() {
        let text = "最初はみんなそうですからまずは店の中を案内しますね"
        let segment = Segment(start: 0, end: 5, text: text, words: words(text, from: 0))
        XCTAssertEqual(SentenceBuilder.build(from: [segment]).map(\.source), [text])
        let question = "料理は得意ですかいえあまり自信がありません"
        let other = Segment(start: 0, end: 4, text: question, words: words(question, from: 0))
        XCTAssertEqual(SentenceBuilder.build(from: [other]).map(\.source), ["料理は得意ですか", "いえあまり自信がありません"])
    }

    func testSplitsLongUnpunctuatedCasualSpeechAtWeakFinals() {
        let text = "実はレジの使い方が全然わからなくて困ってるんだよ大丈夫あとで教えてあげるから心配しないで"
        let segment = Segment(start: 0, end: 9, text: text, words: words(text, from: 0))
        let sentences = SentenceBuilder.build(from: [segment])
        XCTAssertEqual(sentences.first?.source, "実はレジの使い方が全然わからなくて困ってるんだよ")
        XCTAssertEqual(sentences.map(\.source).joined(), text)
    }

    func testVeryLongRunWithoutAnyCueIsForcedToBreak() {
        let text = String(repeating: "漢字語彙", count: 40)
        let segment = Segment(start: 0, end: 32, text: text, words: words(text, from: 0))
        let sentences = SentenceBuilder.build(from: [segment])
        XCTAssertGreaterThan(sentences.count, 1)
        XCTAssertTrue(sentences.allSatisfy { $0.source.count <= 80 })
    }

    func testSegmentsWithoutWordsUseProportionalTiming() {
        let segment = Segment(start: 10, end: 14, text: "はい。いいえ。")
        let sentences = SentenceBuilder.build(from: [segment])
        XCTAssertEqual(sentences.map(\.source), ["はい。", "いいえ。"])
        XCTAssertEqual(sentences[0].start, 10, accuracy: 0.001)
        XCTAssertEqual(sentences[1].end, 14, accuracy: 0.001)
    }

    func testLowProbabilityWordsFlagSentence() {
        let segment = Segment(start: 0, end: 1, text: "むにゃむにゃ。", words: words("むにゃむにゃ。", from: 0, step: 0.1, probability: 0.2))
        XCTAssertEqual(SentenceBuilder.build(from: [segment])[0].flags, [.lowConfidence])
    }

    func testBuildFromCuesKeepsTimecodes() {
        let sentences = SentenceBuilder.build(fromCues: [Cue(start: 1, end: 2, lines: ["一行目", "二行目"])])
        XCTAssertEqual(sentences[0].source, "一行目二行目", "일본어 줄은 띄어 쓰지 않고 잇는다")
        XCTAssertEqual(sentences[0].start, 1)
        let dialogue = SentenceBuilder.build(fromCues: [Cue(start: 1, end: 2, lines: ["-行くよ", "-うん"])])
        XCTAssertEqual(dialogue[0].source, "-行くよ -うん")
    }

    // MARK: 환각 필터

    func testDropsSilentSegments() {
        let segments = [Segment(start: 0, end: 2, text: "本当の台詞"), Segment(start: 5, end: 7, text: "無音の幻")]
        let kept = HallucinationFilter.filter(segments) { start, _ in start < 3 ? 0.1 : 0.0001 }
        XCTAssertEqual(kept.map(\.text), ["本当の台詞"])
    }

    func testDropsKnownPhraseOnlyWhenQuietOrUnsure() {
        let phrase = "ご視聴ありがとうございました。"
        let quiet = HallucinationFilter.filter([Segment(start: 0, end: 2, text: phrase)]) { _, _ in 0.01 }
        XCTAssertTrue(quiet.isEmpty)
        let spoken = HallucinationFilter.filter([Segment(start: 0, end: 2, text: phrase, avgLogProb: -0.2, noSpeechProb: 0.01)]) { _, _ in 0.2 }
        XCTAssertEqual(spoken.count, 1)
    }

    func testDropsKnownPhraseStretchedOverMusic() {
        // 소리는 크지만(음악) 14글자를 5초·14초에 걸쳐 말했다고 나온 경우.
        let stretched = [
            Segment(start: 94.5, end: 109, text: "ご視聴ありがとうございました", avgLogProb: -0.2, noSpeechProb: 0.05),
            Segment(start: 124.5, end: 129.4, text: "ご視聴ありがとうございました", avgLogProb: -0.2, noSpeechProb: 0.05),
        ]
        XCTAssertTrue(HallucinationFilter.filter(stretched) { _, _ in 0.2 }.isEmpty)
        let natural = [Segment(start: 10, end: 11.8, text: "ご視聴ありがとうございました", avgLogProb: -0.2, noSpeechProb: 0.05)]
        XCTAssertEqual(HallucinationFilter.filter(natural) { _, _ in 0.2 }.count, 1, "보통 속도로 말한 실제 대사는 남긴다")
    }

    func testDropsVerySlowSegmentsButKeepsShortInterjections() {
        let kept = HallucinationFilter.filter([
            Segment(start: 0, end: 12, text: "ああ"),
            Segment(start: 20, end: 22, text: "ああ"),
            Segment(start: 30, end: 38, text: "今日は本当にいい天気ですね"),
        ])
        XCTAssertEqual(kept.map(\.start), [20, 30])
    }

    func testCollapsesConsecutiveRepeats() {
        let segments = (0..<6).map { Segment(start: Double($0), end: Double($0) + 1, text: "はい") }
        XCTAssertEqual(HallucinationFilter.filter(segments).count, 2)
    }

    func testDropsLoopingAndHighCompressionSegments() {
        XCTAssertTrue(HallucinationFilter.hasLoop("ありがとうありがとうありがとうありがとうありがとう"))
        XCTAssertTrue(HallucinationFilter.hasLoop("あああああああああああああ"))
        XCTAssertFalse(HallucinationFilter.hasLoop("今日は天気がいいので散歩に行きましょう"))
        XCTAssertFalse(HallucinationFilter.hasLoop("はいはい"))
        let kept = HallucinationFilter.filter([
            Segment(start: 0, end: 1, text: "普通", compressionRatio: 3.0),
            Segment(start: 1, end: 2, text: "ねえねえねえねえねえねえねえ"),
            Segment(start: 2, end: 3, text: "大丈夫"),
        ])
        XCTAssertEqual(kept.map(\.text), ["大丈夫"])
    }

    func testDropsNoSpeechWithLowLogProbAndEmptyText() {
        let kept = HallucinationFilter.filter([
            Segment(start: 0, end: 1, text: "えっと", avgLogProb: -1.4, noSpeechProb: 0.8),
            Segment(start: 1, end: 2, text: "  。 "),
            Segment(start: 2, end: 3, text: "えっと", avgLogProb: -0.3, noSpeechProb: 0.8),
        ])
        XCTAssertEqual(kept.count, 1)
        XCTAssertEqual(kept[0].start, 2)
    }

    // MARK: 지표

    func testCharacterErrorRate() {
        XCTAssertEqual(Metrics.characterErrorRate(reference: "こんにちは", hypothesis: "こんにちは"), 0)
        XCTAssertEqual(Metrics.characterErrorRate(reference: "こんにちは", hypothesis: "こんばんは"), 0.4, accuracy: 0.001)
        XCTAssertEqual(Metrics.characterErrorRate(reference: "今日は、いい天気！", hypothesis: "今日は いい天気"), 0, "구두점과 공백은 무시한다")
        XCTAssertEqual(Metrics.characterErrorRate(reference: "ＡＢＣ１２３", hypothesis: "abc123"), 0, "전각·반각과 대소문자는 같게 본다")
        XCTAssertEqual(Metrics.characterErrorRate(reference: "", hypothesis: "あ"), 1)
        XCTAssertEqual(Metrics.editDistance(Array("kitten"), Array("sitting")), 3)
    }
}
