import Foundation

/// 인식 엔진에 넘길 오디오 한 덩어리. 샘플은 16kHz 모노 Float이다.
public struct AudioChunk: Sendable {
    public var index: Int
    /// 영상 전체 기준 시작 시각(초). 인식 결과에 더해 전체 타임코드를 만든다.
    public var startTime: Double
    public var samples: [Float]
    public var sampleRate: Int

    public var duration: Double { Double(samples.count) / Double(sampleRate) }
    public var endTime: Double { startTime + duration }

    /// 구간의 RMS. 환각 필터의 음성 활동 판단에 쓴다. 시각은 영상 전체 기준이다.
    public func rms(from start: Double, to end: Double) -> Double? {
        let lower = max(0, Int((start - startTime) * Double(sampleRate)))
        let upper = min(samples.count, Int((end - startTime) * Double(sampleRate)))
        guard upper > lower else { return nil }
        var sum = 0.0
        for index in lower..<upper {
            let value = Double(samples[index])
            sum += value * value
        }
        return (sum / Double(upper - lower)).squareRoot()
    }
}

/// 흘러 들어오는 오디오를 무음 경계에서 5~10분 단위로 자른다.
/// 메모리에는 진행 중인 청크 하나만 둔다(10분이면 약 38MB).
public struct AudioChunker {
    public struct Options: Sendable {
        public var sampleRate = 16_000
        public var minDuration: Double = 300
        public var maxDuration: Double = 600
        /// 무음 판정에 쓰는 프레임 길이.
        public var frameDuration: Double = 0.1
        public var silenceRMS: Float = 0.008
        /// 이만큼 무음이 이어지면 그 한가운데서 자른다.
        public var silenceRun: Double = 0.4
        public init() {}
    }

    public let options: Options
    private var buffer: [Float] = []
    private var chunkIndex: Int
    private var chunkStartSample: Int
    /// 최소 길이 이후 구간의 프레임 에너지. 최대 길이에 도달했을 때 가장 조용한 지점을 찾는 데 쓴다.
    private var frameEnergies: [Float] = []
    private var scannedSamples = 0
    private var silentFrames = 0

    private var frameSize: Int { max(1, Int(options.frameDuration * Double(options.sampleRate))) }
    private var minSamples: Int { Int(options.minDuration * Double(options.sampleRate)) }
    private var maxSamples: Int { Int(options.maxDuration * Double(options.sampleRate)) }

    /// - Parameters:
    ///   - startTime: 이어서 처리할 때 디코딩을 시작한 시각(초).
    ///   - startIndex: 이어서 처리할 때의 청크 번호.
    public init(options: Options = Options(), startTime: Double = 0, startIndex: Int = 0) {
        self.options = options
        self.chunkIndex = startIndex
        self.chunkStartSample = Int((startTime * Double(options.sampleRate)).rounded())
        buffer.reserveCapacity(Int(options.maxDuration * Double(options.sampleRate)))
    }

    public var bufferedDuration: Double { Double(buffer.count) / Double(options.sampleRate) }

    public mutating func append(_ samples: [Float]) -> [AudioChunk] {
        buffer.append(contentsOf: samples)
        var emitted: [AudioChunk] = []
        while let cut = nextCut() {
            emitted.append(emit(upTo: cut))
        }
        return emitted
    }

    public mutating func finish() -> AudioChunk? {
        guard !buffer.isEmpty else { return nil }
        return emit(upTo: buffer.count)
    }

    private mutating func nextCut() -> Int? {
        guard buffer.count > minSamples else { return nil }
        if scannedSamples < minSamples { scannedSamples = minSamples }
        let runFrames = max(1, Int((options.silenceRun / options.frameDuration).rounded(.up)))
        while scannedSamples + frameSize <= min(buffer.count, maxSamples) {
            var sum: Float = 0
            for index in scannedSamples..<(scannedSamples + frameSize) {
                sum += buffer[index] * buffer[index]
            }
            let rms = (sum / Float(frameSize)).squareRoot()
            frameEnergies.append(rms)
            scannedSamples += frameSize
            if rms < options.silenceRMS {
                silentFrames += 1
                if silentFrames >= runFrames {
                    return scannedSamples - (silentFrames * frameSize) / 2
                }
            } else {
                silentFrames = 0
            }
        }
        guard buffer.count >= maxSamples else { return nil }
        // 무음을 못 찾았으면 최소 길이 이후 가장 조용한 프레임에서 자른다.
        if let quietest = frameEnergies.indices.min(by: { frameEnergies[$0] < frameEnergies[$1] }) {
            return minSamples + quietest * frameSize + frameSize / 2
        }
        return maxSamples
    }

    private mutating func emit(upTo cut: Int) -> AudioChunk {
        let cut = max(1, min(cut, buffer.count))
        let chunk = AudioChunk(
            index: chunkIndex,
            startTime: Double(chunkStartSample) / Double(options.sampleRate),
            samples: Array(buffer[..<cut]),
            sampleRate: options.sampleRate
        )
        buffer.removeFirst(cut)
        chunkStartSample += cut
        chunkIndex += 1
        frameEnergies.removeAll(keepingCapacity: true)
        scannedSamples = 0
        silentFrames = 0
        return chunk
    }
}
