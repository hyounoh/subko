import XCTest
@testable import SubKoCore

/// 남이 만든 자막·영상 파일에서 온 값이 앱을 죽이거나 터미널을 조작하지 못하는지 확인한다.
final class InputHardeningTests: XCTestCase {
    // MARK: 시각 값

    func testParseTimecodeRejectsNonNumericForms() {
        for raw in ["inf:00", "00:nan", "00:1e400", "00:1e3", "-1:00", "+1:00", "0x10:00", "00:00:-5", "00:.5", "00:5.", "１:００"] {
            XCTAssertNil(SubtitleFile.parseTimecode(raw), raw)
        }
    }

    func testParseTimecodeRejectsValuesBeyondLimit() {
        XCTAssertNotNil(SubtitleFile.parseTimecode("99:59:59,999"))
        XCTAssertNil(SubtitleFile.parseTimecode("100:00:01,000"))
        XCTAssertNil(SubtitleFile.parseTimecode("00:" + String(repeating: "9", count: 400)))
    }

    func testParseSkipsCuesWithInvalidTimes() {
        let content = """
        1
        inf:00 --> 00:00:02,000
        가

        2
        00:00:03,000 --> 00:1e400
        나

        3
        00:00:05,000 --> 00:00:06,000
        다

        """
        let cues = SubtitleFile.parse(content)
        XCTAssertEqual(cues.map(\.text), ["다"])
    }

    func testParseStripsControlCharactersFromText() {
        let content = "1\n00:00:01,000 --> 00:00:02,000\n\u{1B}[2Jこんにちは\u{07}\tせかい\u{9B}\u{7F}\n\n"
        let cues = SubtitleFile.parse(content)
        XCTAssertEqual(cues.first?.lines, ["[2Jこんにちは せかい"])
    }

    // MARK: 정수 변환 (고치기 전에는 프로세스가 죽는다)

    func testTimecodeSurvivesNonFiniteAndHugeValues() {
        XCTAssertEqual(SubtitleFile.timecode(.nan), "00:00:00,000")
        XCTAssertEqual(SubtitleFile.timecode(-.infinity), "00:00:00,000")
        XCTAssertEqual(SubtitleFile.timecode(.infinity), "100:00:00,000")
        XCTAssertEqual(SubtitleFile.timecode(1e300), "100:00:00,000")
    }

    func testReflowSplitSurvivesNonFiniteTimes() {
        let text = String(repeating: "아주 긴 문장이 이어집니다 ", count: 6).trimmingCharacters(in: .whitespaces)
        for (start, end) in [(0.0, Double.infinity), (0.0, Double.nan), (Double.nan, 5.0), (0.0, 1e300)] {
            let cues = KoreanReflow.split(text: text, start: start, end: end, id: 0, rules: .standard)
            XCTAssertFalse(cues.isEmpty)
            XCTAssertLessThan(cues.count, 100)
        }
    }
}

final class ControlCharacterTests: XCTestCase {
    func testRemovesTerminalEscapesAndKeepsOrdinaryText() {
        XCTAssertEqual("\u{1B}[31m빨강\u{1B}[0m".withoutControlCharacters, "[31m빨강[0m")
        XCTAssertEqual("a\u{00}b\u{08}c\u{7F}d\u{9B}e\r\nf".withoutControlCharacters, "abcdef")
        XCTAssertEqual("탭\t하나".withoutControlCharacters, "탭 하나")
        XCTAssertEqual("日本語 한국어 émoji 👨‍👩‍👧".withoutControlCharacters, "日本語 한국어 émoji 👨‍👩‍👧")
    }
}
