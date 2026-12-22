import SwiftUI
import SubKoCore

struct ContentView: View {
    @EnvironmentObject private var model: AppModel
    @State private var isTargeted = false
    @State private var isConfirmingClearAll = false

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 300, ideal: 320, max: 400)
        } detail: {
            if let job = model.selectedJob {
                JobDetailView(job: job)
                    .id(job.id)
            } else {
                DropZone(isTargeted: isTargeted)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            model.add(urls: urls)
            return !urls.isEmpty
        } isTargeted: { isTargeted = $0 }
        .overlay {
            if isTargeted, model.selectedJob != nil {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8]))
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        .alert(item: $model.confirmation) { confirmation in
            switch confirmation {
            case .overwrite(let id, let names):
                return Alert(
                    title: Text("이미 있는 자막 파일을 덮어쓸까요?"),
                    message: Text(names.joined(separator: "\n") + "\n\n영상 파일은 바뀌지 않습니다."),
                    primaryButton: .destructive(Text("덮어쓰기")) { model.allowOverwrite(id) },
                    secondaryButton: .cancel(Text("취소"))
                )
            case .download(_, let megabytes):
                return Alert(
                    title: Text("음성 인식에 필요한 파일을 내려받을까요?"),
                    message: Text("약 \(megabytes)MB를 한 번만 내려받습니다. 인터넷 속도에 따라 몇 분 걸릴 수 있습니다. 내려받은 뒤에는 인터넷 없이도 쓸 수 있습니다."),
                    primaryButton: .default(Text("내려받고 시작")) { model.allowDownload() },
                    secondaryButton: .cancel(Text("취소")) { model.declineDownload() }
                )
            }
        }
    }

    private var sidebar: some View {
        List(selection: $model.selection) {
            Section("작업") {
                ForEach(model.jobs) { job in
                    JobRow(job: job)
                        .tag(job.id)
                        .contextMenu {
                            Button("Finder에서 보기") { model.revealOutputs(job) }
                            Button("목록에서 지우기", role: .destructive) { model.remove(job.id) }
                        }
                }
            }
        }
        .overlay {
            if model.jobs.isEmpty {
                Text("영상을 이 창에 끌어다 놓으세요")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding()
            }
        }
        .safeAreaInset(edge: .bottom) {
            HStack {
                Button("모두 시작") { model.startAllReady() }
                    .disabled(!model.jobs.contains { $0.status == .ready || $0.status == .paused })
                    .help("시작을 기다리는 모든 파일을 차례로 처리합니다")
                Spacer()
                Button("끝난 항목 지우기") { model.clearFinished() }
                    .disabled(!model.jobs.contains { [.done, .failed, .cancelled].contains($0.status) })
                    .help("목록에서만 지웁니다. 만들어진 자막 파일은 그대로 남습니다")
                Button("전체 지우기", role: .destructive) { isConfirmingClearAll = true }
                    .disabled(model.jobs.isEmpty)
                    .help("목록을 모두 비웁니다. 진행 중인 작업은 멈춥니다")
                    .confirmationDialog(
                        "목록의 \(model.jobs.count)개 항목을 모두 지울까요?",
                        isPresented: $isConfirmingClearAll
                    ) {
                        Button("전체 지우기", role: .destructive) { model.clearAll() }
                        Button("취소", role: .cancel) {}
                    } message: {
                        Text(model.isBusy
                            ? "진행 중인 작업은 멈춥니다. 이미 만들어진 자막 파일은 그대로 남습니다."
                            : "이미 만들어진 자막 파일은 그대로 남습니다.")
                    }
            }
            .controlSize(.small)
            .padding(10)
            .background(.bar)
        }
    }
}

struct JobRow: View {
    let job: JobItem

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(job.name)
                .lineLimit(1)
                .truncationMode(.middle)
            HStack(spacing: 6) {
                statusIcon
                Text(statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if job.status == .running {
                ProgressView(value: job.fraction)
                    .controlSize(.small)
                    .accessibilityLabel("진행률")
                    .accessibilityValue("\(Int(job.fraction * 100))퍼센트")
            }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }

    private var statusText: String {
        switch job.status {
        case .running:
            let remaining = Format.remaining(job.remaining)
            return remaining.isEmpty ? job.stage.label : "\(job.stage.label) · \(remaining)"
        case .done:
            return job.summary.map { "완료 · 자막 \($0.cueCount)개" } ?? "완료"
        default:
            return job.status.label
        }
    }

    @ViewBuilder private var statusIcon: some View {
        switch job.status {
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        case .paused: Image(systemName: "pause.circle.fill").foregroundStyle(.secondary)
        case .cancelled: Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
        case .running: Image(systemName: "waveform").foregroundStyle(Color.accentColor)
        case .queued: Image(systemName: "clock").foregroundStyle(.secondary)
        default: Image(systemName: "film").foregroundStyle(.secondary)
        }
    }
}

struct DropZone: View {
    let isTargeted: Bool

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "captions.bubble")
                .font(.system(size: 54, weight: .light))
                .foregroundStyle(isTargeted ? Color.accentColor : .secondary)
                .accessibilityHidden(true)
            Text("일본어 영상을 여기에 끌어다 놓으세요")
                .font(.title2)
            Text("한국어 자막 파일을 영상과 같은 폴더에 만들어 드립니다.\n영상과 소리는 이 맥 밖으로 나가지 않습니다.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Text("⌘O로 파일을 고를 수도 있습니다")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(
                    isTargeted ? Color.accentColor : Color.secondary.opacity(0.35),
                    style: StrokeStyle(lineWidth: 2, dash: [10])
                )
                .padding(24)
        }
    }
}
