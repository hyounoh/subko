import XCTest
@testable import SubKoCore

/// 파일 수십 개를 한꺼번에 넣으면 분석이 동시에 시작된다. 그때도 멈추지 않아야 한다.
final class ConcurrentProbeTests: XCTestCase {
    func testManySimultaneousProbesAllFinish() throws {
        try XCTSkipIf((try? MediaTools.locate("ffprobe")) == nil, "ffprobe가 없어 건너뜁니다")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("subko-probe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("tone.wav")
        let made = try MediaTools.run(try MediaTools.locate("ffmpeg"), [
            "-v", "error", "-y", "-f", "lavfi", "-i", "sine=frequency=440:duration=1", url.path,
        ])
        XCTAssertEqual(made.status, 0)

        let count = 60
        let finished = expectation(description: "모든 분석이 끝난다")
        finished.expectedFulfillmentCount = count
        for _ in 0..<count {
            Task.detached {
                let info = try? MediaProbe.probe(url)
                XCTAssertEqual(info?.audioTracks.count, 1)
                finished.fulfill()
            }
        }
        wait(for: [finished], timeout: 30)
    }
}
