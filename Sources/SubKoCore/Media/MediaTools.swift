import Foundation

/// ffmpeg·ffprobe 실행 파일 위치를 찾는다.
/// 앱 번들에 넣어둔 것 → 환경 변수 → Homebrew → PATH 순으로 본다.
public enum MediaTools {
    public static func locate(_ name: String) throws -> URL {
        let fileManager = FileManager.default
        var candidates: [String] = []
        if let override = ProcessInfo.processInfo.environment["SUBKO_\(name.uppercased())"] {
            candidates.append(override)
        }
        if let bundled = Bundle.main.url(forAuxiliaryExecutable: name)?.path {
            candidates.append(bundled)
        }
        candidates += ["/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)"]
        if let path = ProcessInfo.processInfo.environment["PATH"] {
            candidates += path.split(separator: ":").map { "\($0)/\(name)" }
        }
        for candidate in candidates where fileManager.isExecutableFile(atPath: candidate) {
            return URL(fileURLWithPath: candidate)
        }
        throw SubKoError.toolMissing(name)
    }

    /// 짧게 끝나는 명령을 실행하고 표준 출력을 통째로 받는다.
    static func run(_ tool: URL, _ arguments: [String]) throws -> (status: Int32, stdout: Data, stderr: String) {
        let process = Process()
        process.executableURL = tool
        process.arguments = arguments
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        try process.run()
        // 두 파이프를 동시에 비워야 큰 출력에서 막히지 않는다.
        // 오류 출력은 전용 스레드에서 읽는다. 공용 작업 풀에 맡기면, 이 함수가 여러 개 동시에 불려
        // 풀의 스레드를 모두 붙잡고 기다릴 때 읽는 작업이 영영 시작되지 못한다.
        var errorData = Data()
        let errorRead = DispatchSemaphore(value: 0)
        let reader = Thread {
            errorData = err.fileHandleForReading.readDataToEndOfFile()
            errorRead.signal()
        }
        reader.start()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        errorRead.wait()
        process.waitUntilExit()
        return (process.terminationStatus, data, String(decoding: errorData, as: UTF8.self))
    }
}

public struct AudioTrack: Codable, Hashable, Sendable, Identifiable {
    /// 컨테이너 안에서의 스트림 번호(ffmpeg `-map 0:<index>`).
    public var index: Int
    public var codec: String
    public var language: String?
    public var title: String?
    public var channels: Int
    public var isDefault: Bool
    public var id: Int { index }

    public var isJapanese: Bool {
        guard let language = language?.lowercased() else { return false }
        return ["ja", "jpn", "jp", "japanese"].contains(language)
    }

    public var displayName: String {
        var parts: [String] = []
        if let language, language != "und" { parts.append(Self.languageName(language)) }
        if let title, !title.isEmpty { parts.append(title) }
        parts.append(channels == 1 ? "모노" : channels == 2 ? "스테레오" : "\(channels)채널")
        return parts.joined(separator: " · ")
    }

    static func languageName(_ code: String) -> String {
        Locale(identifier: "ko").localizedString(forLanguageCode: code) ?? code
    }
}

public struct SubtitleTrack: Codable, Hashable, Sendable, Identifiable {
    public var index: Int
    public var codec: String
    public var language: String?
    public var title: String?
    public var id: Int { index }

    /// 글자로 된 자막만 번역할 수 있다. 그림 자막(PGS, VobSub)은 건너뛴다.
    public var isText: Bool {
        ["subrip", "srt", "ass", "ssa", "mov_text", "webvtt", "text"].contains(codec.lowercased())
    }

    public var isJapanese: Bool {
        guard let language = language?.lowercased() else { return false }
        return ["ja", "jpn", "jp", "japanese"].contains(language)
    }

    public var displayName: String {
        var parts: [String] = []
        if let language, language != "und" { parts.append(AudioTrack.languageName(language)) }
        if let title, !title.isEmpty { parts.append(title) }
        if !isText { parts.append("그림 자막(번역 불가)") }
        return parts.isEmpty ? "자막 \(index)" : parts.joined(separator: " · ")
    }
}

public struct MediaInfo: Codable, Hashable, Sendable {
    public var url: URL
    public var duration: Double
    public var fileSize: Int64
    public var audioTracks: [AudioTrack]
    public var subtitleTracks: [SubtitleTrack]
    /// 영상 옆에 놓인 자막 파일(같은 이름).
    public var sidecarSubtitles: [URL]

    /// 기본 오디오 트랙: 일본어로 표시된 것 → 기본 트랙 → 첫 번째.
    public var preferredAudioTrack: AudioTrack? {
        audioTracks.first(where: \.isJapanese) ?? audioTracks.first(where: \.isDefault) ?? audioTracks.first
    }

    /// 번역만 하기에 쓸 수 있는 일본어 내장 자막.
    public var preferredSubtitleTrack: SubtitleTrack? {
        let text = subtitleTracks.filter(\.isText)
        return text.first(where: \.isJapanese) ?? (text.count == 1 && text[0].language == nil ? text[0] : nil)
    }

    public var hasTranslatableSubtitles: Bool {
        preferredSubtitleTrack != nil || !sidecarSubtitles.isEmpty
    }
}

public enum MediaProbe {
    private struct ProbeOutput: Decodable {
        struct Stream: Decodable {
            var index: Int
            var codec_type: String?
            var codec_name: String?
            var channels: Int?
            var tags: [String: String]?
            var disposition: [String: Int]?
        }
        struct Format: Decodable {
            var duration: String?
        }
        var streams: [Stream]?
        var format: Format?
    }

    public static func probe(_ url: URL) throws -> MediaInfo {
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            throw SubKoError.unreadableFile(url.path)
        }
        let ffprobe = try MediaTools.locate("ffprobe")
        let result = try MediaTools.run(ffprobe, [
            "-v", "error", "-print_format", "json", "-show_format", "-show_streams", url.path,
        ])
        guard result.status == 0, let output = try? JSONDecoder().decode(ProbeOutput.self, from: result.stdout) else {
            throw SubKoError.mediaFailure("지원하지 않는 형식이거나 손상된 파일입니다.")
        }
        func tag(_ stream: ProbeOutput.Stream, _ key: String) -> String? {
            stream.tags?.first(where: { $0.key.lowercased() == key })?.value
        }
        let streams = output.streams ?? []
        let audio = streams.filter { $0.codec_type == "audio" }.map { stream in
            AudioTrack(
                index: stream.index, codec: stream.codec_name ?? "?", language: tag(stream, "language"),
                title: tag(stream, "title"), channels: stream.channels ?? 2,
                isDefault: stream.disposition?["default"] == 1
            )
        }
        let subtitles = streams.filter { $0.codec_type == "subtitle" }.map { stream in
            SubtitleTrack(index: stream.index, codec: stream.codec_name ?? "?", language: tag(stream, "language"), title: tag(stream, "title"))
        }
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return MediaInfo(
            url: url,
            duration: Double(output.format?.duration ?? "") ?? 0,
            fileSize: (attributes?[.size] as? NSNumber)?.int64Value ?? 0,
            audioTracks: audio,
            subtitleTracks: subtitles,
            sidecarSubtitles: sidecarSubtitles(for: url)
        )
    }

    /// 영상과 이름이 같은 자막 파일을 찾는다. 이 앱이 만든 한국어 결과물(.ko.*)은 제외한다.
    public static func sidecarSubtitles(for url: URL) -> [URL] {
        let directory = url.deletingLastPathComponent()
        let base = url.deletingPathExtension().lastPathComponent
        let extensions: Set<String> = ["srt", "vtt", "ass", "ssa"]
        let excluded: Set<String> = ["ko", "kor", "ko-ja", "dual"]
        guard let items = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return [] }
        return items.filter { item in
            guard extensions.contains(item.pathExtension.lowercased()) else { return false }
            let name = item.deletingPathExtension().lastPathComponent
            guard name == base || name.hasPrefix(base + ".") else { return false }
            let suffix = name == base ? "" : String(name.dropFirst(base.count + 1)).lowercased()
            return !excluded.contains(suffix)
        }.sorted { lhs, rhs in
            // 일본어로 표시된 파일을 앞에 둔다.
            let rank: (URL) -> Int = { ["ja", "jpn", "jp"].contains($0.deletingPathExtension().pathExtension.lowercased()) ? 0 : 1 }
            return (rank(lhs), lhs.lastPathComponent) < (rank(rhs), rhs.lastPathComponent)
        }
    }

    /// 내장 자막 트랙을 꺼내 큐로 읽는다.
    public static func extractSubtitles(from url: URL, track: SubtitleTrack) throws -> [Cue] {
        let ffmpeg = try MediaTools.locate("ffmpeg")
        let result = try MediaTools.run(ffmpeg, [
            "-nostdin", "-v", "error", "-i", url.path, "-map", "0:\(track.index)", "-f", "srt", "-",
        ])
        guard result.status == 0 else {
            throw SubKoError.mediaFailure("내장 자막을 꺼내지 못했습니다. \(result.stderr.prefix(200))")
        }
        return SubtitleFile.parse(String(decoding: result.stdout, as: UTF8.self))
    }

    /// 옆에 있는 자막 파일을 읽는다. ASS/SSA는 ffmpeg로 SRT로 바꿔 읽는다.
    public static func readSidecar(_ url: URL) throws -> [Cue] {
        if ["ass", "ssa"].contains(url.pathExtension.lowercased()) {
            let ffmpeg = try MediaTools.locate("ffmpeg")
            let result = try MediaTools.run(ffmpeg, ["-nostdin", "-v", "error", "-i", url.path, "-f", "srt", "-"])
            guard result.status == 0 else {
                throw SubKoError.mediaFailure("자막 파일을 읽지 못했습니다. \(result.stderr.prefix(200))")
            }
            return SubtitleFile.parse(String(decoding: result.stdout, as: UTF8.self))
        }
        return try SubtitleFile.read(url: url)
    }

    /// 자막이 일본어인지 가나 비율로 판단한다.
    public static func looksJapanese(_ cues: [Cue]) -> Bool {
        let sample = cues.prefix(200).map(\.text).joined()
        guard !sample.isEmpty else { return false }
        let kana = sample.unicodeScalars.filter { (0x3041...0x30FF).contains($0.value) }.count
        return Double(kana) / Double(sample.unicodeScalars.count) > 0.1
    }
}
