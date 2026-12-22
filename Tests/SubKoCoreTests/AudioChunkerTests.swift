import XCTest
@testable import SubKoCore

final class AudioChunkerTests: XCTestCase {
    private var options: AudioChunker.Options {
        var options = AudioChunker.Options()
        options.sampleRate = 1000
        options.minDuration = 5
        options.maxDuration = 10
        return options
    }

    private func tone(_ seconds: Double, amplitude: Float = 0.5) -> [Float] {
        (0..<Int(seconds * 1000)).map { amplitude * sin(Float($0) * 0.3) }
    }

    private func silence(_ seconds: Double) -> [Float] {
        [Float](repeating: 0, count: Int(seconds * 1000))
    }

    func testCutsInTheMiddleOfSilenceAfterMinimum() {
        var chunker = AudioChunker(options: options)
        let chunks = chunker.append(tone(6) + silence(1) + tone(2))
        XCTAssertEqual(chunks.count, 1)
        XCTAssertEqual(chunks[0].startTime, 0)
        XCTAssertGreaterThan(chunks[0].duration, 6.0)
        XCTAssertLessThan(chunks[0].duration, 7.0)
    }

    func testSilenceBeforeMinimumIsIgnored() {
        var chunker = AudioChunker(options: options)
        XCTAssertTrue(chunker.append(tone(2) + silence(1) + tone(1.5)).isEmpty)
    }

    func testForcedCutAtQuietestPointWhenNoSilence() {
        var chunker = AudioChunker(options: options)
        // 7.0~7.2초만 조용하지만 무음 기준에는 못 미친다.
        let audio = tone(7) + tone(0.2, amplitude: 0.05) + tone(4)
        let chunks = chunker.append(audio)
        XCTAssertEqual(chunks.count, 1)
        XCTAssertEqual(chunks[0].duration, 7.1, accuracy: 0.11)
    }

    func testChunksAreContiguousAndCoverEverything() {
        var chunker = AudioChunker(options: options)
        var audio: [Float] = []
        for _ in 0..<5 { audio += tone(6.3) + silence(0.7) }
        var chunks: [AudioChunk] = []
        // 실제 디코딩처럼 조금씩 나눠 넣는다.
        for start in stride(from: 0, to: audio.count, by: 777) {
            chunks += chunker.append(Array(audio[start..<min(start + 777, audio.count)]))
        }
        if let last = chunker.finish() { chunks.append(last) }
        XCTAssertEqual(chunks.map(\.index), Array(0..<chunks.count))
        XCTAssertEqual(chunks.reduce(0) { $0 + $1.samples.count }, audio.count)
        for (previous, next) in zip(chunks, chunks.dropFirst()) {
            XCTAssertEqual(previous.endTime, next.startTime, accuracy: 0.0011)
            XCTAssertLessThanOrEqual(previous.duration, 10.001)
        }
        XCTAssertEqual(chunks.flatMap(\.samples), audio)
    }

    func testResumeContinuesIndexAndTimeOffset() {
        var chunker = AudioChunker(options: options, startTime: 123.5, startIndex: 4)
        _ = chunker.append(tone(3))
        let last = chunker.finish()
        XCTAssertEqual(last?.index, 4)
        XCTAssertEqual(last?.startTime ?? 0, 123.5, accuracy: 0.001)
    }

    func testFinishOnEmptyReturnsNil() {
        var chunker = AudioChunker(options: options)
        XCTAssertNil(chunker.finish())
    }

    func testChunkRMSUsesAbsoluteTime() {
        let chunk = AudioChunk(index: 0, startTime: 100, samples: silence(1) + tone(1), sampleRate: 1000)
        XCTAssertEqual(chunk.rms(from: 100, to: 101) ?? 1, 0, accuracy: 0.0001)
        XCTAssertGreaterThan(chunk.rms(from: 101, to: 102) ?? 0, 0.2)
        XCTAssertNil(chunk.rms(from: 200, to: 201))
    }
}
