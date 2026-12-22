import XCTest
@testable import SubKoCore

final class SharedOptionsTests: XCTestCase {
    func testCopiesCommonSettingsButKeepsPerFileChoices() {
        var template = JobOptions()
        template.preset = .accurate
        template.translator = .claude
        template.claudeModel = "claude-opus-5-5"
        template.hints = "田中、春香"
        template.translation.tone = .banmal
        template.rules = .strict
        template.outputs = [.korean, .dual]
        template.source = .embedded(trackIndex: 3)
        template.audioTrackIndex = 2
        template.overwrite = true

        var other = JobOptions()
        other.source = .sidecar(path: "/tmp/a.ja.srt")
        other.audioTrackIndex = 5

        let result = other.adoptingSharedSettings(from: template)

        XCTAssertEqual(result.preset, .accurate)
        XCTAssertEqual(result.translator, .claude)
        XCTAssertEqual(result.claudeModel, "claude-opus-5-5")
        XCTAssertEqual(result.hints, "田中、春香")
        XCTAssertEqual(result.translation.tone, .banmal)
        XCTAssertEqual(result.rules, .strict)
        XCTAssertEqual(result.outputs, [.korean, .dual])
        // 파일마다 다른 것은 그대로 둔다.
        XCTAssertEqual(result.source, .sidecar(path: "/tmp/a.ja.srt"))
        XCTAssertEqual(result.audioTrackIndex, 5)
        XCTAssertFalse(result.overwrite)
    }
}
