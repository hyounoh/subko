import SwiftUI
import SubKoCore
import SubKoEngines

struct JobDetailView: View {
    @EnvironmentObject private var model: AppModel
    let job: JobItem
    @State private var showReview = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                switch job.status {
                case .analyzing:
                    ProgressView("영상을 살펴보는 중…")
                case .ready, .paused, .cancelled:
                    if job.status != .ready { resumeNotice }
                    SetupView(job: job)
                case .queued:
                    Label("앞선 작업이 끝나면 시작합니다.", systemImage: "clock")
                        .foregroundStyle(.secondary)
                    Button("대기 취소") { model.cancel(job.id) }
                case .running:
                    progress
                case .done:
                    done
                case .failed:
                    failed
                }
            }
            .padding(24)
            .frame(maxWidth: 720, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .sheet(isPresented: $showReview) {
            ReviewView(job: job)
                .environmentObject(model)
                .frame(minWidth: 960, minHeight: 620)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(job.name)
                .font(.title2.weight(.semibold))
                .textSelection(.enabled)
            if let info = job.info {
                Text("\(Format.duration(info.duration)) · \(Format.fileSize(info.fileSize))")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var resumeNotice: some View {
        Label(
            job.status == .paused ? "멈춘 작업입니다. 다시 시작하면 끝난 곳부터 이어서 합니다." : "취소한 작업입니다. 다시 시작하면 이미 끝낸 부분은 건너뜁니다.",
            systemImage: "arrow.clockwise"
        )
        .foregroundStyle(.secondary)
    }

    private var progress: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(job.stage.label)
                .font(.headline)
            ProgressView(value: job.fraction)
                .accessibilityLabel(job.stage.label)
                .accessibilityValue("\(Int(job.fraction * 100))퍼센트")
            HStack {
                Text("\(Int(job.fraction * 100))%")
                    .monospacedDigit()
                Text(Format.remaining(job.remaining))
                if !job.detail.isEmpty { Text("· \(job.detail)") }
                Spacer()
            }
            .foregroundStyle(.secondary)
            if job.options.translator == .claude || job.options.revisesContext {
                Label("이 작업은 자막 글자만 Claude API로 보냅니다.", systemImage: "network")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if (job.info?.duration ?? 0) > 1800 {
                Text("긴 영상은 전원을 연결해 두면 더 빨리 끝납니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button("멈춤") { model.pause(job.id) }
                    .help("지금까지 끝낸 부분은 남겨 두고 멈춥니다")
                Button("취소", role: .cancel) { model.cancel(job.id) }
            }
        }
    }

    private var done: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("자막을 만들었습니다", systemImage: "checkmark.circle.fill")
                .font(.headline)
                .foregroundStyle(.green)
            VStack(alignment: .leading, spacing: 4) {
                ForEach(job.outputs, id: \.self) { path in
                    Text(URL(fileURLWithPath: path).lastPathComponent)
                        .font(.body.monospaced())
                        .textSelection(.enabled)
                }
            }
            if let summary = job.summary {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                    GridRow { Text("자막 수").foregroundStyle(.secondary); Text("\(summary.cueCount)개") }
                    GridRow {
                        Text("읽기 속도").foregroundStyle(.secondary)
                        Text(String(format: "%.0f%%가 기준 이내", summary.readingSpeedCompliance * 100))
                    }
                    GridRow {
                        Text("확인하면 좋은 곳").foregroundStyle(.secondary)
                        Text(summary.flaggedCount == 0 ? "없음" : "\(summary.flaggedCount)곳")
                    }
                    if let revision = summary.revisionMessage {
                        GridRow { Text("문맥 다듬기").foregroundStyle(.secondary); Text(revision) }
                    }
                    GridRow { Text("걸린 시간").foregroundStyle(.secondary); Text(Format.duration(summary.elapsed)) }
                }
            }
            HStack {
                Button("Finder에서 보기") { model.revealOutputs(job) }
                ForEach(AppModel.players, id: \.bundleID) { player in
                    let installed = AppModel.applicationURL(bundleID: player.bundleID) != nil
                    Button("\(player.name)로 열기") { model.open(job, withBundleID: player.bundleID) }
                        .disabled(!installed)
                        .help(installed ? "영상과 자막을 함께 엽니다" : "\(player.name)가 설치되어 있지 않습니다")
                }
            }
            HStack {
                Button("자막 검수하기") { showReview = true }
                    .keyboardShortcut("e")
                    .disabled(job.fingerprint == nil)
                    .help("원문과 번역을 나란히 보며 고칩니다")
                Button("설정을 바꿔 다시 만들기") { model.reopen(job.id) }
                .help("이미 끝낸 음성 인식은 다시 하지 않습니다")
            }
        }
    }

    private var failed: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(job.errorMessage ?? "알 수 없는 문제로 실패했습니다.", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .textSelection(.enabled)
            Text("원본 영상 파일은 바뀌지 않았습니다.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if job.info != nil {
                SetupView(job: job, startLabel: "다시 시도")
            } else {
                Button("목록에서 지우기") { model.remove(job.id) }
            }
        }
    }
}

/// 시작 전에 확인하는 설정. 트랙, 자막 원본, 인식·번역 방식을 고른다.
struct SetupView: View {
    @EnvironmentObject private var model: AppModel
    let job: JobItem
    var startLabel = "시작"

    private func bind<Value>(_ keyPath: WritableKeyPath<JobOptions, Value>) -> Binding<Value> {
        Binding(
            get: { job.options[keyPath: keyPath] },
            set: { value in model.setOptions(job.id) { $0[keyPath: keyPath] = value } }
        )
    }

    private var sourceChoices: [(label: String, source: SubtitleSource)] {
        guard let info = job.info else { return [] }
        var choices: [(String, SubtitleSource)] = []
        for track in info.subtitleTracks where track.isText {
            choices.append(("내장 자막 번역: \(track.displayName)", .embedded(trackIndex: track.index)))
        }
        for url in info.sidecarSubtitles {
            choices.append(("자막 파일 번역: \(url.lastPathComponent)", .sidecar(path: url.path)))
        }
        if !info.audioTracks.isEmpty {
            choices.append(("소리를 받아써서 만들기", .recognize))
        }
        return choices
    }

    /// 이미 받아쓴 결과가 있으면 번역 시간만 계산한다.
    private func estimate(_ info: MediaInfo) -> Double {
        var options = job.options
        if job.hasCachedRecognition, options.source.isRecognition {
            options.source = .sidecar(path: "")
        }
        return Pipeline.estimatedSeconds(duration: info.duration, options: options)
    }

    var body: some View {
        let options = job.options
        VStack(alignment: .leading, spacing: 16) {
            if let info = job.info, info.hasTranslatableSubtitles {
                Label("일본어 자막이 이미 있습니다. 번역만 하면 훨씬 빠르고 싱크가 정확합니다.", systemImage: "sparkles")
                    .foregroundStyle(.secondary)
            }
            if job.hasCachedRecognition, options.source.isRecognition {
                Label("전에 받아쓴 결과가 남아 있어 음성 인식을 건너뜁니다.", systemImage: "clock.arrow.circlepath")
                    .foregroundStyle(.secondary)
            }
            if job.isOnExternalVolume {
                Label("외장·네트워크 드라이브에 있는 파일입니다. 드라이브 속도에 따라 더 오래 걸릴 수 있고, 처리 중에 연결이 끊기면 멈췄다가 이어서 할 수 있습니다.", systemImage: "externaldrive")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Form {
                if sourceChoices.count > 1 {
                    Picker("자막 원본", selection: bind(\.source)) {
                        ForEach(sourceChoices, id: \.source) { choice in
                            Text(choice.label).tag(choice.source)
                        }
                    }
                }
                if options.source.isRecognition, let info = job.info {
                    Picker("오디오 트랙", selection: bind(\.audioTrackIndex)) {
                        ForEach(info.audioTracks) { track in
                            Text(track.displayName).tag(Optional(track.index))
                        }
                    }
                    .help("일본어 대사가 들어 있는 트랙을 고르세요")
                    Picker("인식 품질", selection: bind(\.preset)) {
                        ForEach(ModelPreset.allCases, id: \.self) { preset in
                            Text(preset.label).tag(preset)
                        }
                    }
                    Text(options.preset.summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Picker("번역", selection: bind(\.translator)) {
                    ForEach(TranslatorKind.allCases, id: \.self) { kind in
                        Text(kind.label).tag(kind)
                    }
                }
                if options.translator == .claude {
                    Label(
                        model.claudeKeySaved
                            ? "자막 글자만 Anthropic 서버로 전송됩니다. 영상과 소리는 전송되지 않습니다."
                            : "설정(⌘,)에서 Claude API 키를 먼저 입력하세요.",
                        systemImage: model.claudeKeySaved ? "network" : "key"
                    )
                    .font(.caption)
                    .foregroundStyle(model.claudeKeySaved ? Color.secondary : Color.orange)
                } else {
                    Text("이 맥 안에서만 번역합니다. 말투와 용어집은 Claude API 번역에서 더 잘 반영됩니다.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Toggle("문맥 다듬기", isOn: Binding(
                    get: { options.revisesContext },
                    set: { value in model.setOptions(job.id) { $0.revise = value } }
                ))
                .help("번역이 끝난 뒤 Claude가 영상 전체 흐름을 보고 이름 표기, 호칭, 장면에 맞지 않는 번역을 고칩니다")
                if options.revisesContext {
                    Label(
                        model.claudeKeySaved
                            ? "번역이 끝나면 받아쓴 원문과 번역 글자를 Anthropic 서버로 보내 다듬습니다. 영상과 소리는 보내지 않습니다."
                            : "문맥 다듬기에는 Claude API 키가 필요합니다. 설정(⌘,)에서 먼저 입력하세요.",
                        systemImage: model.claudeKeySaved ? "network" : "key"
                    )
                    .font(.caption)
                    .foregroundStyle(model.claudeKeySaved ? Color.secondary : Color.orange)
                }
                TextField("작품명·인물명 (선택)", text: bind(\.hints), prompt: Text("예: 田中、春香、カレー食堂"))
                    .help("일본어 표기로 적어 두면 Claude 번역이 잘못 받아쓴 이름을 바로잡습니다")
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .padding(.horizontal, -20)

            HStack(spacing: 12) {
                Button(startLabel) { model.requestStart(job.id) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled((options.translator == .claude || options.revisesContext) && !model.claudeKeySaved)
                if let info = job.info {
                    Text("예상 소요 시간: 약 \(Format.duration(estimate(info)))")
                        .foregroundStyle(.secondary)
                }
            }
            let others = model.otherWaitingJobs(than: job.id)
            if !others.isEmpty {
                let allSame = others.allSatisfy { $0.options.adoptingSharedSettings(from: options) == $0.options }
                HStack(spacing: 8) {
                    Button("대기 중인 다른 \(others.count)개에도 이 설정 적용") {
                        model.applyOptionsToWaiting(from: job.id)
                    }
                    .disabled(allSame)
                    .help("인식 품질, 번역 방식, 작품명·인물명을 아직 시작하지 않은 모든 파일에 똑같이 맞춥니다. 오디오 트랙과 자막 원본은 파일마다 그대로 둡니다")
                    if allSame {
                        Label("모두 같은 설정입니다", systemImage: "checkmark")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Text("말투, 용어집, 내보낼 자막 종류는 설정(⌘,)에서 바꿀 수 있습니다.")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
    }
}
