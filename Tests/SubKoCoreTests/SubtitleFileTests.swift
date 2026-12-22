import XCTest
@testable import SubKoCore

final class SubtitleFileTests: XCTestCase {
    func testTimecodeFormatsHoursAndMilliseconds() {
        XCTAssertEqual(SubtitleFile.timecode(3723.4567), "01:02:03,457")
        XCTAssertEqual(SubtitleFile.timecode(0.0004), "00:00:00,000")
        XCTAssertEqual(SubtitleFile.timecode(59.9996), "00:01:00,000")
        XCTAssertEqual(SubtitleFile.timecode(1.5, separator: "."), "00:00:01.500")
    }

    func testParseTimecodeAcceptsSRTAndVTT() {
        XCTAssertEqual(SubtitleFile.parseTimecode("01:02:03,457")!, 3723.457, accuracy: 0.0001)
        XCTAssertEqual(SubtitleFile.parseTimecode("02:03.500")!, 123.5, accuracy: 0.0001)
        XCTAssertNil(SubtitleFile.parseTimecode("abc"))
    }

    func testSRTRoundTrip() {
        let cues = [
            Cue(start: 1, end: 2.5, lines: ["안녕하세요"]),
            Cue(start: 3, end: 5, lines: ["두 줄짜리", "자막입니다"]),
        ]
        let parsed = SubtitleFile.parse(SubtitleFile.srt(from: cues))
        XCTAssertEqual(parsed.map(\.lines), cues.map(\.lines))
        XCTAssertEqual(parsed[1].start, 3, accuracy: 0.001)
        XCTAssertEqual(parsed[1].end, 5, accuracy: 0.001)
    }

    func testParseHandlesCRLFBOMAndTags() {
        let raw = "\u{FEFF}1\r\n00:00:01,000 --> 00:00:02,000\r\n<i>こんにちは</i>\r\n\r\n2\r\n00:00:03,000 --> 00:00:04,000\r\n{\\an8}上の字幕\r\n"
        let cues = SubtitleFile.parse(raw)
        XCTAssertEqual(cues.map(\.text), ["こんにちは", "上の字幕"])
    }

    func testParseVTTWithCueSettings() {
        let raw = "WEBVTT\n\n00:01.000 --> 00:02.500 line:90% align:center\nこんにちは\n"
        let cues = SubtitleFile.parse(raw)
        XCTAssertEqual(cues.count, 1)
        XCTAssertEqual(cues[0].end, 2.5, accuracy: 0.001)
    }

    func testParseSkipsMalformedBlocks() {
        let raw = "1\nnot a timing line\ntext\n\n2\n00:00:01,000 --> 00:00:02,000\n정상\n"
        XCTAssertEqual(SubtitleFile.parse(raw).map(\.text), ["정상"])
    }

    func testVTTOutputUsesDotSeparator() {
        let text = SubtitleFile.vtt(from: [Cue(start: 1, end: 2, lines: ["가"])])
        XCTAssertTrue(text.hasPrefix("WEBVTT\n\n00:00:01.000 --> 00:00:02.000\n가"))
    }

    func testShiftMovesCuesAndDropsThoseBeforeZero() {
        let cues = [Cue(start: 0.2, end: 0.8, lines: ["a"]), Cue(start: 2, end: 3, lines: ["b"])]
        let later = SubtitleFile.shifted(cues, byMilliseconds: 500)
        XCTAssertEqual(later[0].start, 0.7, accuracy: 0.001)
        let earlier = SubtitleFile.shifted(cues, byMilliseconds: -1000)
        XCTAssertEqual(earlier.map(\.text), ["b"])
        XCTAssertEqual(earlier[0].start, 1, accuracy: 0.001)
        // 일부만 0 아래로 내려가면 0에 맞춘다.
        let clamped = SubtitleFile.shifted(cues, byMilliseconds: -500)
        XCTAssertEqual(clamped[0].start, 0, accuracy: 0.001)
        XCTAssertEqual(clamped[0].end, 0.3, accuracy: 0.001)
    }

    func testDualPutsSourceAboveKorean() {
        let sentences = [Sentence(id: 0, start: 0, end: 2, source: "こんにちは", translation: "안녕하세요")]
        let korean = [Cue(start: 0, end: 2, lines: ["안녕하세요"], sentenceIDs: [0])]
        XCTAssertEqual(SubtitleFile.dual(korean: korean, sentences: sentences)[0].lines, ["こんにちは", "안녕하세요"])
    }

    func testDualSplitsSourceWhenSentenceSpansSeveralCues() {
        let source = "私は昨日、友達と一緒に映画を見てから、ご飯を食べました。"
        let sentences = [Sentence(id: 5, start: 0, end: 8, source: source, translation: "")]
        let korean = [
            Cue(start: 0, end: 4, lines: ["저는 어제 친구와 영화를 보고"], sentenceIDs: [5]),
            Cue(start: 4, end: 8, lines: ["밥을 먹었습니다"], sentenceIDs: [5]),
        ]
        let dual = SubtitleFile.dual(korean: korean, sentences: sentences)
        XCTAssertEqual(dual.count, 2)
        XCTAssertEqual(dual[0].lines[0] + dual[1].lines[0], source, "원문이 중복되거나 빠지지 않고 나뉜다")
        XCTAssertFalse(dual[0].lines[0].isEmpty)
        XCTAssertFalse(dual[1].lines[0].isEmpty)
        XCTAssertEqual(dual[1].lines.last, "밥을 먹었습니다")
    }

    func testDualJoinsSourcesOfMergedCue() {
        let sentences = [
            Sentence(id: 0, start: 0, end: 1, source: "え？"),
            Sentence(id: 1, start: 1, end: 2, source: "何？"),
        ]
        let dual = SubtitleFile.dual(korean: [Cue(start: 0, end: 2, lines: ["어? 뭐?"], sentenceIDs: [0, 1])], sentences: sentences)
        XCTAssertEqual(dual[0].lines, ["え？ 何？", "어? 뭐?"])
    }

    func testReadFallsBackToShiftJIS() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("subko-sjis-\(UUID().uuidString).srt")
        defer { try? FileManager.default.removeItem(at: url) }
        try "1\n00:00:01,000 --> 00:00:02,000\nこんにちは\n".data(using: .shiftJIS)!.write(to: url)
        XCTAssertEqual(try SubtitleFile.read(url: url).map(\.text), ["こんにちは"])
    }
}
