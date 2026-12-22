import SwiftUI
import SubKoCore
import SubKoEngines

@MainActor
final class ReviewModel: ObservableObject {
    @Published var sentences: [Sentence] = []
    @Published var selection: Set<Int> = []
    @Published var onlyFlagged = false
    @Published var shiftMilliseconds = 0
    @Published var busyMessage: String?
    @Published var notice: String?
    /// 문장별 표시(문장 자체의 표시 + 그 문장에서 나온 자막의 가독성 문제).
    @Published private(set) var flags: [Int: Set<ReviewFlag>] = [:]

    let job: JobItem
    private let pipeline: Pipeline
    private var task: Task<Void, Never>?

    init(job: JobItem, pipeline: Pipeline) {
        self.job = job
        self.pipeline = pipeline
        if let fingerprint = job.fingerprint {
            sentences = pipeline.store.loadSentences(fingerprint) ?? []
        }
        refreshFlags()
    }

    var visible: [Sentence] {
        onlyFlagged ? sentences.filter { !(flags[$0.id] ?? []).isEmpty } : sentences
    }

    var flaggedCount: Int { flags.values.filter { !$0.isEmpty }.count }

    func refreshFlags() {
        var result = Dictionary(uniqueKeysWithValues: sentences.map { ($0.id, $0.flags) })
        let cues = KoreanReflow.buildCues(from: sentences, rules: job.options.rules)
        for issue in QualityCheck.evaluate(cues, rules: job.options.rules).issues {
            for id in cues[issue.cueIndex].sentenceIDs {
                result[id, default: []].insert(issue.flag)
            }
        }
        flags = result
    }

    func setTranslation(_ text: String, for id: Int) {
        guard let index = sentences.firstIndex(where: { $0.id == id }), sentences[index].translation != text else { return }
        sentences[index].translation = text
        sentences[index].edited = true
        // 사람이 확인한 문장이므로 번역 관련 표시는 지운다.
        sentences[index].flags.subtract([.glossaryMissed, .numberMismatch, .culturalExpression, .empty, .lowConfidence])
        scheduleSave()
    }

    /// 입력할 때마다 디스크에 쓰지 않도록, 입력이 잠시 멈추면 저장하고 표시를 다시 계산한다.
    private var saveTask: Task<Void, Never>?

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled else { return }
            save()
            refreshFlags()
        }
    }

    /// 미뤄 둔 저장을 지금 끝낸다. 내보내거나 창을 닫기 전에 부른다.
    func flush() {
        saveTask?.cancel()
        saveTask = nil
        save()
        refreshFlags()
    }

    private func save() {
        guard let fingerprint = job.fingerprint else { return }
        try? pipeline.store.saveSentences(sentences, fingerprint: fingerprint)
    }

    func export() {
        flush()
        do {
            let urls = try Exporter.export(
                sentences, for: job.url, kinds: job.options.outputs, rules: job.options.rules,
                shiftMilliseconds: shiftMilliseconds
            )
            notice = "자막 파일 \(urls.count)개를 다시 저장했습니다."
        } catch {
            notice = "저장하지 못했습니다. \(error.localizedDescription)"
        }
    }

    private func run(_ message: String, _ operation: @escaping () async throws -> [Sentence]) {
        busyMessage = message
        task = Task {
            do {
                sentences = try await operation()
                selection = []
                refreshFlags()
                notice = nil
            } catch {
                notice = error.localizedDescription
            }
            busyMessage = nil
        }
    }

    func retranslateSelection(options: JobOptions) {
        guard let fingerprint = job.fingerprint, !selection.isEmpty else { return }
        flush()
        let ids = selection
        let current = sentences
        let pipeline = pipeline
        run("선택한 \(ids.count)줄을 다시 번역하는 중…") {
            try await pipeline.retranslate(current, ids: ids, options: options, fingerprint: fingerprint)
        }
    }

    func rerecognizeSelection(options: JobOptions) {
        guard let fingerprint = job.fingerprint else { return }
        flush()
        let selected = sentences.filter { selection.contains($0.id) }
        guard let start = selected.map(\.start).min(), let end = selected.map(\.end).max() else { return }
        let current = sentences
        let pipeline = pipeline
        let url = job.url
        run("선택한 구간을 다시 받아쓰는 중…") {
            try await pipeline.rerecognize(current, from: start, to: end, url: url, options: options, fingerprint: fingerprint)
        }
    }

    func cancel() {
        task?.cancel()
    }
}

struct ReviewView: View {
    @EnvironmentObject private var app: AppModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: ReviewModel
    @State private var showGlossary = false
    @State private var glossaryDraft = ""

    init(job: JobItem) {
        _model = StateObject(wrappedValue: ReviewModel(job: job, pipeline: Engines.pipeline()))
    }

    /// 지금 설정의 말투·용어집을 반영한 옵션.
    private var currentOptions: JobOptions {
        var options = model.job.options
        options.translation = app.settings.defaults.translation
        options.claudeModel = app.settings.defaults.claudeModel
        return options
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            if model.sentences.isEmpty {
                ContentUnavailableView("검수할 자막이 없습니다", systemImage: "captions.bubble", description: Text("작업 기록을 찾지 못했습니다. 자막을 다시 만들어 주세요."))
            } else {
                List(selection: $model.selection) {
                    ForEach(model.visible) { sentence in
                        ReviewRow(sentence: sentence, flags: model.flags[sentence.id] ?? []) { text in
                            model.setTranslation(text, for: sentence.id)
                        }
                        .tag(sentence.id)
                    }
                }
                .listStyle(.inset(alternatesRowBackgrounds: true))
            }
            Divider()
            footer
        }
        .disabled(model.busyMessage != nil)
        .overlay {
            if let message = model.busyMessage {
                VStack(spacing: 12) {
                    ProgressView()
                    Text(message)
                    Button("취소") { model.cancel() }
                }
                .padding(24)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .sheet(isPresented: $showGlossary) { glossarySheet }
    }

    private var toolbar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("자막 검수")
                    .font(.headline)
                Text("\(model.sentences.count)줄 중 확인하면 좋은 곳 \(model.flaggedCount)곳")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Toggle("확인 필요한 줄만", isOn: $model.onlyFlagged)
                .toggleStyle(.checkbox)
            Button("용어집…") {
                glossaryDraft = app.settings.defaults.translation.glossary.text
                showGlossary = true
            }
            Button("다시 번역") { model.retranslateSelection(options: currentOptions) }
                .disabled(model.selection.isEmpty)
                .help("선택한 줄만 지금 설정(용어집·말투)으로 다시 번역합니다")
            if model.job.options.source.isRecognition {
                Button("다시 받아쓰기") { model.rerecognizeSelection(options: currentOptions) }
                    .disabled(model.selection.isEmpty)
                    .help("선택한 구간의 소리를 다시 인식하고 번역합니다")
            }
        }
        .padding(12)
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Stepper(value: $model.shiftMilliseconds, in: -60_000...60_000, step: 100) {
                HStack(spacing: 4) {
                    Text("싱크 조정")
                    TextField("밀리초", value: $model.shiftMilliseconds, format: .number)
                        .frame(width: 70)
                        .multilineTextAlignment(.trailing)
                    Text("ms")
                }
            }
            .help("양수면 자막이 늦게, 음수면 일찍 나옵니다")
            if let notice = model.notice {
                Text(notice)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer()
            Button("다시 내보내기") {
                model.export()
                app.markReviewed(model.job.id, sentences: model.sentences)
            }
            .keyboardShortcut("s")
            Button("닫기") {
                model.flush()
                app.markReviewed(model.job.id, sentences: model.sentences)
                dismiss()
            }
                .keyboardShortcut(.cancelAction)
        }
        .padding(12)
    }

    private var glossarySheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("용어집")
                .font(.headline)
            Text("한 줄에 하나씩 `田中=다나카` 형식으로 적습니다. 저장한 뒤 고칠 줄을 선택하고 '다시 번역'을 누르면 반영됩니다.")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextEditor(text: $glossaryDraft)
                .font(.body.monospaced())
                .frame(minHeight: 180)
                .accessibilityLabel("용어집")
            HStack {
                Spacer()
                Button("취소") { showGlossary = false }
                    .keyboardShortcut(.cancelAction)
                Button("저장") {
                    app.settings.defaults.translation.glossary = Glossary(text: glossaryDraft)
                    showGlossary = false
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 440)
    }
}

private struct ReviewRow: View {
    let sentence: Sentence
    let flags: Set<ReviewFlag>
    let commit: (String) -> Void
    @State private var draft: String

    init(sentence: Sentence, flags: Set<ReviewFlag>, commit: @escaping (String) -> Void) {
        self.sentence = sentence
        self.flags = flags
        self.commit = commit
        _draft = State(initialValue: sentence.translation)
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(Format.timestamp(sentence.start))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 52, alignment: .trailing)
            Text(sentence.source)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .leading, spacing: 4) {
                TextField("번역", text: $draft, axis: .vertical)
                    .textFieldStyle(.plain)
                    .onChange(of: draft) { _, text in commit(text) }
                    .accessibilityLabel("번역: \(sentence.source)")
                if !flags.isEmpty || sentence.edited {
                    HStack(spacing: 6) {
                        ForEach(flags.sorted { $0.rawValue < $1.rawValue }, id: \.self) { flag in
                            Text(flag.label)
                                .font(.caption2)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.orange.opacity(0.2), in: Capsule())
                        }
                        if sentence.edited {
                            Text("직접 수정함")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 4)
        .onChange(of: sentence.translation) { _, text in
            if text != draft { draft = text }
        }
    }
}
