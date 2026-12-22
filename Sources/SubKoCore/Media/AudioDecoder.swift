import Foundation

/// 영상에서 선택한 오디오 트랙만 16kHz 모노로 디코딩해 조금씩 흘려보낸다.
/// 원본은 읽기 전용으로 열고, 영상 스트림은 디코딩하지 않으며, 임시 파일도 만들지 않는다.
/// 파이프가 차면 ffmpeg가 스스로 멈추므로 메모리 사용량은 파일 크기와 무관하다.
public final class AudioDecoder {
    public static let sampleRate = 16_000

    private let process = Process()
    private let output = Pipe()
    private let errorPipe = Pipe()
    private let url: URL
    private var leftover = Data()
    private var errorText = ""
    private let errorQueue = DispatchQueue(label: "subko.ffmpeg.stderr")
    private var finished = false

    /// - Parameters:
    ///   - streamIndex: ffprobe가 알려준 오디오 스트림 번호.
    ///   - startTime: 이어서 처리할 때 건너뛸 지점(초).
    ///   - duration: 일부 구간만 읽을 때의 길이(초).
    public init(url: URL, streamIndex: Int, startTime: Double = 0, duration: Double? = nil) throws {
        self.url = url
        let ffmpeg = try MediaTools.locate("ffmpeg")
        var arguments = ["-nostdin", "-v", "error"]
        if startTime > 0 {
            arguments += ["-ss", String(format: "%.3f", startTime)]
        }
        if let duration {
            arguments += ["-t", String(format: "%.3f", duration)]
        }
        arguments += [
            "-i", url.path, "-map", "0:\(streamIndex)", "-vn", "-sn", "-dn",
            "-ac", "1", "-ar", String(Self.sampleRate), "-f", "f32le", "-",
        ]
        process.executableURL = ffmpeg
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = errorPipe
        process.standardInput = FileHandle.nullDevice
        errorPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let self else { return }
            self.errorQueue.sync { self.errorText += String(decoding: data, as: UTF8.self) }
        }
        try process.run()
    }

    deinit {
        stop()
    }

    /// 다음 샘플 묶음을 읽는다. 끝나면 nil.
    public func read(maxSamples: Int = 160_000) throws -> [Float]? {
        guard !finished else { return nil }
        let wanted = maxSamples * MemoryLayout<Float>.size
        var data = leftover
        leftover = Data()
        while data.count < wanted {
            let block = output.fileHandleForReading.availableData
            if block.isEmpty { break }
            data.append(block)
        }
        if data.isEmpty {
            try finish()
            return nil
        }
        let usable = data.count - data.count % MemoryLayout<Float>.size
        if usable < data.count {
            leftover = data.subdata(in: usable..<data.count)
        }
        guard usable > 0 else { return try read(maxSamples: maxSamples) }
        return data.prefix(usable).withUnsafeBytes { raw in
            Array(raw.bindMemory(to: Float.self))
        }
    }

    private func finish() throws {
        finished = true
        process.waitUntilExit()
        errorPipe.fileHandleForReading.readabilityHandler = nil
        guard process.terminationStatus != 0, process.terminationReason != .uncaughtSignal else { return }
        // 처리 중 드라이브가 분리된 경우를 일반 오류와 구분한다.
        if !FileManager.default.fileExists(atPath: url.path) {
            throw SubKoError.volumeDisconnected(url.path)
        }
        let message = errorQueue.sync { errorText }
        throw SubKoError.mediaFailure(String(message.trimmingCharacters(in: .whitespacesAndNewlines).suffix(300)))
    }

    public func stop() {
        errorPipe.fileHandleForReading.readabilityHandler = nil
        if process.isRunning {
            process.terminate()
        }
        finished = true
    }
}
