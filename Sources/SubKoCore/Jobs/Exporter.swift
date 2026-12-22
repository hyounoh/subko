import Foundation

/// 문장 목록을 자막 파일로 내보낸다. 검수 화면에서 고친 뒤 다시 내보낼 때도 쓴다.
public enum Exporter {
    public static func outputURL(for video: URL, kind: OutputKind) -> URL {
        let base = video.deletingPathExtension().lastPathComponent
        return video.deletingLastPathComponent().appendingPathComponent("\(base).\(kind.suffix)")
    }

    /// 이미 있어서 덮어쓰게 될 파일들.
    public static func existingOutputs(for video: URL, kinds: Set<OutputKind>) -> [URL] {
        kinds.map { outputURL(for: video, kind: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
            .sorted { $0.path < $1.path }
    }

    public static func render(_ sentences: [Sentence], kind: OutputKind, rules: SubtitleRules, shiftMilliseconds: Int = 0) -> String {
        let korean = KoreanReflow.buildCues(from: sentences, rules: rules)
        let cues: [Cue]
        switch kind {
        case .korean, .vtt: cues = korean
        case .japanese: cues = JapaneseCues.buildCues(from: sentences)
        case .dual: cues = SubtitleFile.dual(korean: korean, sentences: sentences)
        }
        let shifted = shiftMilliseconds == 0 ? cues : SubtitleFile.shifted(cues, byMilliseconds: shiftMilliseconds)
        return kind == .vtt ? SubtitleFile.vtt(from: shifted) : SubtitleFile.srt(from: shifted)
    }

    @discardableResult
    public static func export(
        _ sentences: [Sentence], for video: URL, kinds: Set<OutputKind>, rules: SubtitleRules,
        shiftMilliseconds: Int = 0
    ) throws -> [URL] {
        var written: [URL] = []
        for kind in OutputKind.allCases where kinds.contains(kind) {
            let url = outputURL(for: video, kind: kind)
            try SubtitleFile.write(render(sentences, kind: kind, rules: rules, shiftMilliseconds: shiftMilliseconds), to: url)
            written.append(url)
        }
        return written
    }
}
