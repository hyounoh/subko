import SwiftUI
import SubKoCore
import SubKoEngines
import Translation

struct SettingsView: View {
    var body: some View {
        TabView {
            TranslationSettings()
                .tabItem { Label("번역", systemImage: "character.bubble") }
            SubtitleSettings()
                .tabItem { Label("자막", systemImage: "captions.bubble") }
            RecognitionSettings()
                .tabItem { Label("음성 인식", systemImage: "waveform") }
            AboutSettings()
                .tabItem { Label("정보", systemImage: "info.circle") }
        }
        .frame(width: 560, height: 520)
    }
}

private struct TranslationSettings: View {
    @EnvironmentObject private var model: AppModel
    @State private var keyDraft = ""
    @State private var glossaryDraft = ""
    @State private var appleInstalled: Bool?
    @State private var downloadConfiguration: TranslationSession.Configuration?

    var body: some View {
        Form {
            Section("기본 번역 방식") {
                Picker("번역", selection: $model.settings.defaults.translator) {
                    ForEach(TranslatorKind.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                if let appleInstalled {
                    HStack {
                        Label(
                            appleInstalled ? "기기 내 번역: 일본어·한국어 준비됨" : "기기 내 번역: 번역 언어를 내려받아야 합니다",
                            systemImage: appleInstalled ? "checkmark.circle" : "arrow.down.circle"
                        )
                        .foregroundStyle(.secondary)
                        if !appleInstalled {
                            Button("내려받기") {
                                downloadConfiguration = TranslationSession.Configuration(
                                    source: Locale.Language(identifier: "ja"), target: Locale.Language(identifier: "ko")
                                )
                            }
                        }
                    }
                    .font(.caption)
                }
            }
            Section("문맥 다듬기") {
                Toggle("번역이 끝나면 영상 전체 흐름을 보고 다듬기", isOn: Binding(
                    get: { model.settings.defaults.revisesContext },
                    set: { model.settings.defaults.revise = $0 }
                ))
                Text("이름 표기, 호칭, 장면에 맞지 않는 번역을 Claude가 고칩니다. 기기 내 번역과 함께 쓸 수 있고, Claude API 키가 필요합니다. 받아쓴 원문과 번역 글자만 전송합니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("Claude API") {
                HStack {
                    SecureField("API 키", text: $keyDraft, prompt: Text(model.claudeKeySaved ? "저장됨 (바꾸려면 새 키 입력)" : "sk-ant-…"))
                    Button("저장") {
                        model.saveClaudeKey(keyDraft)
                        keyDraft = ""
                    }
                    .disabled(keyDraft.isEmpty)
                    if model.claudeKeySaved {
                        Button("지우기", role: .destructive) { model.saveClaudeKey("") }
                    }
                }
                Picker("모델", selection: $model.settings.defaults.claudeModel) {
                    ForEach(ClaudeTranslator.selectableModels, id: \.self) { Text($0).tag($0) }
                }
                Text("키는 이 맥의 키체인에만 보관합니다. Claude 번역을 쓰면 자막 글자만 Anthropic 서버로 전송되고, 영상과 소리는 전송되지 않습니다. 사용량만큼 API 요금이 듭니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("말투와 호칭") {
                Picker("말투", selection: $model.settings.defaults.translation.tone) {
                    ForEach(Tone.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Picker("호칭", selection: $model.settings.defaults.translation.honorifics) {
                    ForEach(HonorificStyle.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Toggle("자막용으로 간결하게 옮기기", isOn: $model.settings.defaults.translation.concise)
                TextField("작품·인물 메모", text: $model.settings.defaults.translation.styleNotes, prompt: Text("예: 하루카는 모두에게 반말, 점장에게만 존댓말"), axis: .vertical)
                    .lineLimit(2...4)
                Text("말투·호칭·메모는 Claude 번역에만 반영됩니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("용어집") {
                TextEditor(text: $glossaryDraft)
                    .font(.body.monospaced())
                    .frame(height: 90)
                    .accessibilityLabel("용어집")
                    .onChange(of: glossaryDraft) { _, text in
                        model.settings.defaults.translation.glossary = Glossary(text: text)
                    }
                Text("한 줄에 하나씩 `田中=다나카` 형식으로 적습니다. 인물 이름과 작품 고유 명칭의 표기를 고정합니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task {
            glossaryDraft = model.settings.defaults.translation.glossary.text
            appleInstalled = await AppleTranslator.isInstalled()
        }
        .translationTask(downloadConfiguration) { session in
            // 시스템이 번역 언어 내려받기 창을 띄운다.
            try? await session.prepareTranslation()
            appleInstalled = await AppleTranslator.isInstalled()
        }
    }
}

private struct SubtitleSettings: View {
    @EnvironmentObject private var model: AppModel

    private func outputBinding(_ kind: OutputKind) -> Binding<Bool> {
        Binding(
            get: { model.settings.defaults.outputs.contains(kind) },
            set: { isOn in
                if isOn {
                    model.settings.defaults.outputs.insert(kind)
                } else if model.settings.defaults.outputs.count > 1 {
                    model.settings.defaults.outputs.remove(kind)
                }
            }
        )
    }

    var body: some View {
        let rules: SubtitleRules = model.settings.useStrictRules ? .strict : .standard
        Form {
            Section("만들 자막") {
                ForEach(OutputKind.allCases, id: \.self) { kind in
                    Toggle(kind.label, isOn: outputBinding(kind))
                }
                Text("자막은 영상과 같은 폴더에 `영상이름.ko.srt` 같은 이름으로 저장됩니다. 이중 자막과 원어 자막은 일본어 공부에 쓰기 좋습니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("읽기 편한 정도") {
                Picker("기준", selection: $model.settings.useStrictRules) {
                    Text("보통 (개인 시청용)").tag(false)
                    Text("엄격 (방송 자막 수준)").tag(true)
                }
                LabeledContent("한 줄 길이", value: "\(Int(rules.lineLength))자 이내, 최대 \(rules.maxLines)줄")
                LabeledContent("읽기 속도", value: "초당 \(Int(rules.charactersPerSecond))자 이내")
                LabeledContent("표시 시간", value: String(format: "%.0f초 ~ %.0f초", rules.minDuration, rules.maxDuration))
                Text("기준을 넘는 자막은 임의로 줄이지 않고 검수 화면에 표시합니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

private struct RecognitionSettings: View {
    @EnvironmentObject private var model: AppModel
    @State private var cacheSize: Int64 = 0

    var body: some View {
        Form {
            Section("기본 인식 품질") {
                Picker("품질", selection: $model.settings.defaults.preset) {
                    ForEach(ModelPreset.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                ForEach(ModelPreset.allCases, id: \.self) { preset in
                    let downloaded = WhisperKitRecognizer(preset: preset).isDownloaded
                    LabeledContent(preset.label) {
                        VStack(alignment: .trailing, spacing: 2) {
                            Text(downloaded ? "내려받음" : "처음 쓸 때 약 \(preset.downloadSizeMB)MB 내려받기")
                            Text(preset.summary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.trailing)
                        }
                    }
                }
            }
            Section("시작 방식") {
                Toggle("파일을 넣으면 바로 시작하기", isOn: $model.settings.autoStart)
                Text("꺼 두면 오디오 트랙과 번역 방식을 확인한 뒤 시작합니다. 덮어쓸 자막 파일이 있거나 내려받을 파일이 있을 때는 켜 두어도 먼저 물어봅니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("저장 위치") {
                LabeledContent("인식 파일과 작업 기록") {
                    Button("Finder에서 보기") {
                        NSWorkspace.shared.activateFileViewerSelecting([JobStore.defaultRoot])
                    }
                }
                LabeledContent("작업 기록 (\(ByteCountFormatter.string(fromByteCount: cacheSize, countStyle: .file)))") {
                    Button("비우기") {
                        model.clearCache()
                        cacheSize = model.cacheSize()
                    }
                    .disabled(model.isBusy || cacheSize == 0)
                }
                Text("음성 인식은 모두 이 맥 안에서 처리합니다. 작업 기록을 남겨 두면 같은 영상을 다시 넣었을 때 인식을 건너뜁니다. 비워도 만들어진 자막 파일은 그대로 남습니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task { cacheSize = model.cacheSize() }
    }
}

private struct AboutSettings: View {
    private let notices: [(name: String, license: String, note: String)] = [
        ("WhisperKit (Argmax)", "MIT", "기기 내 음성 인식"),
        ("swift-transformers (Hugging Face)", "Apache 2.0", "WhisperKit에 들어 있는 글자 처리 코드"),
        ("Whisper 모델 (OpenAI)", "MIT", "large-v3, large-v3-turbo의 Core ML 변환본"),
        ("swift-argument-parser (Apple)", "Apache 2.0", "명령줄 도구"),
        ("FFmpeg", "LGPL/GPL", "앱에 포함하지 않고, 이 맥에 설치된 것을 실행합니다"),
    ]

    var body: some View {
        Form {
            Section("SubKo") {
                LabeledContent("버전", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "-")
                Text("일본어 영상의 소리를 받아쓰고 한국어로 옮겨 자막 파일을 만듭니다. 영상과 소리는 이 맥 밖으로 나가지 않으며, 원본 영상 파일은 읽기만 합니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("사용한 오픈 소스") {
                ForEach(notices, id: \.name) { notice in
                    LabeledContent(notice.name) {
                        VStack(alignment: .trailing, spacing: 2) {
                            Text(notice.license)
                            Text(notice.note)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}
