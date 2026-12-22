import AppKit
import Foundation
import SubKoCore
import SubKoEngines

enum JobStatus: String, Codable {
    case analyzing   // 파일을 살펴보는 중
    case ready       // 설정을 확인하고 시작을 기다리는 중
    case queued      // 차례를 기다리는 중
    case running
    case paused      // 멈춤. 이어서 하면 끝난 곳부터 다시 시작한다
    case done
    case failed
    case cancelled

    var label: String {
        switch self {
        case .analyzing: return "살펴보는 중"
        case .ready: return "시작 대기"
        case .queued: return "차례 대기"
        case .running: return "진행 중"
        case .paused: return "멈춤"
        case .done: return "완료"
        case .failed: return "실패"
        case .cancelled: return "취소됨"
        }
    }
}

struct JobSummary: Codable, Hashable {
    var cueCount: Int
    var readingSpeedCompliance: Double
    var flaggedCount: Int
    var elapsed: Double
    var reusedChunks: Int
    /// 문맥 다듬기 결과 한 줄 요약. 다듬기를 켜지 않았거나 예전 기록이면 nil.
    var revisionMessage: String?
}

struct JobItem: Identifiable, Codable, Hashable {
    var id = UUID()
    var path: String
    /// 앱을 다시 열어도 파일에 접근할 수 있도록 보관하는 북마크.
    var bookmark: Data?
    var info: MediaInfo?
    var options: JobOptions
    var status: JobStatus = .analyzing
    var fingerprint: String?
    var outputs: [String] = []
    var summary: JobSummary?
    var errorMessage: String?
    /// 같은 파일을 전에 받아쓴 결과가 남아 있는지. 있으면 인식을 건너뛴다.
    var hasCachedRecognition = false
    /// 외장·네트워크 드라이브에 있는 파일인지.
    var isOnExternalVolume = false

    // 실행 중에만 쓰는 값. 저장하지 않는다.
    var stage: Stage = .analyze
    var fraction: Double = 0
    var remaining: Double?
    var detail: String = ""

    enum CodingKeys: String, CodingKey {
        case id, path, bookmark, info, options, status, fingerprint, outputs, summary, errorMessage
        case hasCachedRecognition, isOnExternalVolume
    }

    var url: URL { URL(fileURLWithPath: path) }
    var name: String { url.lastPathComponent }
}

struct AppSettings: Codable, Equatable {
    /// 새 작업에 적용할 기본 옵션.
    var defaults = JobOptions()
    var useStrictRules = false
    /// 파일을 넣으면 확인 없이 바로 시작한다. 여러 파일을 한꺼번에 맡길 때 편하다.
    var autoStart = false
}

enum PendingConfirmation: Identifiable {
    case overwrite(jobID: UUID, names: [String])
    case download(jobID: UUID, megabytes: Int)

    var id: String {
        switch self {
        case .overwrite(let id, _): return "overwrite-\(id)"
        case .download(let id, _): return "download-\(id)"
        }
    }
}

@MainActor
final class AppModel: ObservableObject {
    @Published var jobs: [JobItem] = []
    @Published var selection: UUID?
    @Published var settings: AppSettings { didSet { saveSettings() } }
    @Published var confirmation: PendingConfirmation?
    @Published var claudeKeySaved: Bool = Keychain.read(Keychain.claudeAccount) != nil

    let pipeline = Engines.pipeline()
    private var runningTask: Task<Void, Never>?
    private var runningID: UUID?
    private var activity: NSObjectProtocol?
    /// 인식 파일을 내려받아도 되는지 물어보는 동안 기다리는 작업들.
    private var waitingForDownload: Set<UUID> = []
    private static let settingsKey = "settings.v1"
    private var queueURL: URL { JobStore.defaultRoot.appendingPathComponent("queue.json") }

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.settingsKey),
           let saved = try? JSONDecoder().decode(AppSettings.self, from: data) {
            settings = saved
        } else {
            settings = AppSettings()
        }
        restoreQueue()
    }

    var selectedJob: JobItem? { jobs.first { $0.id == selection } }
    var isBusy: Bool { runningID != nil }

    // MARK: 저장과 복원

    private func saveSettings() {
        if let data = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(data, forKey: Self.settingsKey)
        }
    }

    private func saveQueue() {
        try? FileManager.default.createDirectory(at: JobStore.defaultRoot, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(jobs) {
            try? data.write(to: queueURL, options: .atomic)
        }
    }

    /// 앱을 다시 열었을 때 큐를 되살린다. 진행 중이던 작업은 '멈춤'으로 바꿔 이어서 할 수 있게 한다.
    private func restoreQueue() {
        guard let data = try? Data(contentsOf: queueURL),
              var saved = try? JSONDecoder().decode([JobItem].self, from: data) else { return }
        for index in saved.indices {
            if let bookmark = saved[index].bookmark {
                var stale = false
                if let url = try? URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &stale) {
                    saved[index].path = url.path
                }
            }
            switch saved[index].status {
            case .running, .queued: saved[index].status = .paused
            // 살펴보다가 앱이 꺼진 항목은 아래에서 다시 살펴본다.
            case .analyzing: if saved[index].info != nil { saved[index].status = .ready }
            default: break
            }
            if saved[index].status == .failed, saved[index].errorMessage == nil {
                saved[index].errorMessage = "파일을 다시 추가해 주세요."
            }
        }
        jobs = saved
        selection = jobs.first?.id
        for job in jobs where job.status == .analyzing { analyze(job.id) }
    }

    private func update(_ id: UUID, save: Bool = true, _ change: (inout JobItem) -> Void) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        change(&jobs[index])
        if save { saveQueue() }
    }

    // MARK: 파일 추가

    static let supportedExtensions: Set<String> = [
        "mp4", "mkv", "mov", "avi", "webm", "m4v", "mp3", "m4a", "wav", "flac", "aiff", "ts", "flv", "wmv", "ogg", "opus", "aac",
    ]

    func add(urls: [URL]) {
        var lastAdded: UUID?
        for url in urls where Self.supportedExtensions.contains(url.pathExtension.lowercased()) {
            let standardized = url.standardizedFileURL
            if let existing = jobs.first(where: { $0.path == standardized.path }) {
                lastAdded = existing.id
                continue
            }
            var options = settings.defaults
            options.rules = settings.useStrictRules ? .strict : .standard
            var job = JobItem(path: standardized.path, options: options)
            job.bookmark = try? standardized.bookmarkData()
            jobs.append(job)
            lastAdded = job.id
            analyze(job.id)
        }
        if let lastAdded { selection = lastAdded }
        saveQueue()
    }

    private func analyze(_ id: UUID) {
        guard let job = jobs.first(where: { $0.id == id }) else { return }
        let url = job.url
        let store = pipeline.store
        Task {
            let result = await Task.detached { Result { try MediaProbe.probe(url) } }.value
            // 같은 파일을 다시 넣었는지 지문으로 확인한다(이름이 바뀌어도 알아본다).
            let fingerprint = await Task.detached { try? Fingerprint.of(file: url) }.value
            let cached = fingerprint.flatMap { store.loadState($0) }?.recognitionComplete ?? false
            let values = try? url.resourceValues(forKeys: [.volumeIsInternalKey, .volumeIsLocalKey])
            let external = values?.volumeIsInternal == false || values?.volumeIsLocal == false
            update(id) { job in
                job.fingerprint = fingerprint
                job.hasCachedRecognition = cached
                job.isOnExternalVolume = external
                switch result {
                case .success(let info):
                    job.info = info
                    if info.audioTracks.isEmpty, !info.hasTranslatableSubtitles {
                        job.status = .failed
                        job.errorMessage = SubKoError.noAudioTrack.localizedDescription
                    } else {
                        job.options.audioTrackIndex = info.preferredAudioTrack?.index
                        // 일본어 자막이 이미 있으면 번역만 하는 쪽을 기본으로 제안한다.
                        if let track = info.preferredSubtitleTrack {
                            job.options.source = .embedded(trackIndex: track.index)
                        } else if let sidecar = info.sidecarSubtitles.first {
                            job.options.source = .sidecar(path: sidecar.path)
                        } else {
                            job.options.source = .recognize
                        }
                        job.status = .ready
                    }
                case .failure(let error):
                    job.status = .failed
                    job.errorMessage = error.localizedDescription
                }
            }
            // 실행 인자 `-autoStart YES`로도 켤 수 있다(자동화용).
            if settings.autoStart || UserDefaults.standard.bool(forKey: "autoStart"),
               jobs.first(where: { $0.id == id })?.status == .ready {
                requestStartWithoutPrompts(id)
            }
        }
    }

    func setOptions(_ id: UUID, _ change: (inout JobOptions) -> Void) {
        update(id) { change(&$0.options) }
    }

    /// 아직 시작하지 않은 다른 파일들. 설정을 한꺼번에 맞출 대상이다.
    func otherWaitingJobs(than id: UUID) -> [JobItem] {
        jobs.filter { $0.id != id && ($0.status == .ready || $0.status == .analyzing) }
    }

    /// 이 파일의 설정을 아직 시작하지 않은 다른 파일 모두에 적용한다.
    func applyOptionsToWaiting(from id: UUID) {
        guard let template = jobs.first(where: { $0.id == id })?.options else { return }
        for other in otherWaitingJobs(than: id) {
            update(other.id, save: false) { $0.options = $0.options.adoptingSharedSettings(from: template) }
        }
        saveQueue()
    }

    // MARK: 시작 전 확인

    /// 시작을 요청한다. 덮어쓸 파일이나 내려받을 모델이 있으면 먼저 사용자에게 묻는다.
    func requestStart(_ id: UUID) {
        guard let job = jobs.first(where: { $0.id == id }) else { return }
        let existing = Exporter.existingOutputs(for: job.url, kinds: job.options.outputs)
        if !existing.isEmpty, !job.options.overwrite {
            confirmation = .overwrite(jobID: id, names: existing.map(\.lastPathComponent))
            return
        }
        confirmDownloadThenEnqueue(id)
    }

    func allowOverwrite(_ id: UUID) {
        update(id) { $0.options.overwrite = true }
        confirmDownloadThenEnqueue(id)
    }

    /// 이 작업을 시작하려면 내려받아야 하는 인식 파일의 용량(MB). 필요 없으면 0.
    private func pendingDownload(for job: JobItem) -> Int {
        guard job.options.source.isRecognition else { return 0 }
        // 이미 끝낸 인식 결과가 있으면 인식 파일이 없어도 된다.
        let cached = job.fingerprint.flatMap { pipeline.store.loadState($0) }?.recognitionComplete ?? false
        return cached ? 0 : WhisperKitRecognizer(preset: job.options.preset).pendingDownloadMB
    }

    private func confirmDownloadThenEnqueue(_ id: UUID) {
        guard let job = jobs.first(where: { $0.id == id }) else { return }
        let pending = pendingDownload(for: job)
        if pending > 0 {
            waitingForDownload.insert(id)
            confirmation = .download(jobID: id, megabytes: pending)
            return
        }
        enqueue(id)
    }

    /// 내려받기를 허락하면, 같은 이유로 기다리던 작업을 모두 시작한다.
    func allowDownload() {
        let waiting = waitingForDownload
        waitingForDownload = []
        for id in jobs.map(\.id) where waiting.contains(id) {
            enqueue(id)
        }
    }

    func declineDownload() {
        waitingForDownload = []
    }

    /// 완료한 작업을 설정 화면으로 되돌린다. 다시 만들면 기존 자막 파일을 덮어쓴다.
    func reopen(_ id: UUID) {
        update(id) { job in
            job.status = .ready
            job.options.overwrite = true
        }
    }

    func enqueue(_ id: UUID) {
        update(id) { job in
            // 말투·용어집·자막 규칙·출력 종류는 시작하는 시점의 전체 설정을 따른다.
            job.options.translation = settings.defaults.translation
            job.options.claudeModel = settings.defaults.claudeModel
            job.options.outputs = settings.defaults.outputs
            job.options.rules = settings.useStrictRules ? .strict : .standard
            job.status = .queued
            job.errorMessage = nil
            job.fraction = 0
            job.remaining = nil
        }
        processNext()
    }

    func startAllReady() {
        for job in jobs where job.status == .ready || job.status == .paused {
            requestStartWithoutPrompts(job.id)
        }
    }

    /// 여러 파일을 한꺼번에 시작할 때는 묻지 않고, 덮어쓰기가 필요한 파일만 건너뛴다.
    private func requestStartWithoutPrompts(_ id: UUID) {
        guard let job = jobs.first(where: { $0.id == id }) else { return }
        if !job.options.overwrite, !Exporter.existingOutputs(for: job.url, kinds: job.options.outputs).isEmpty {
            update(id) {
                $0.status = .failed
                $0.errorMessage = "같은 이름의 자막 파일이 이미 있습니다. 이 파일을 선택해 덮어쓰기를 확인한 뒤 시작하세요."
            }
            return
        }
        let pending = pendingDownload(for: job)
        if pending > 0 {
            waitingForDownload.insert(id)
            if confirmation == nil { confirmation = .download(jobID: id, megabytes: pending) }
            return
        }
        enqueue(id)
    }

    // MARK: 실행

    private func processNext() {
        guard runningID == nil, let next = jobs.first(where: { $0.status == .queued }) else {
            if runningID == nil, let activity {
                ProcessInfo.processInfo.endActivity(activity)
                self.activity = nil
            }
            return
        }
        if activity == nil {
            // 긴 작업 중에 맥이 잠들지 않게 한다.
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled], reason: "자막 생성"
            )
        }
        let id = next.id
        let url = next.url
        let options = next.options
        runningID = id
        update(id) { $0.status = .running; $0.stage = .analyze }
        let pipeline = pipeline
        runningTask = Task { @MainActor [weak self] in
            do {
                let result = try await pipeline.run(url, options: options) { progress in
                    Task { @MainActor [weak self] in
                        self?.update(id, save: false) { job in
                            guard job.status == .running else { return }
                            job.stage = progress.stage
                            job.fraction = max(job.fraction, progress.fraction)
                            job.remaining = progress.remaining
                            job.detail = progress.detail
                        }
                    }
                }
                self?.finish(id) { job in
                    job.status = .done
                    job.fraction = 1
                    job.fingerprint = result.fingerprint
                    job.outputs = result.outputs.map(\.path)
                    job.summary = JobSummary(
                        cueCount: result.report.cueCount,
                        readingSpeedCompliance: result.report.readingSpeedCompliance,
                        flaggedCount: result.report.flaggedCueCount + result.sentences.filter { !$0.flags.isEmpty }.count,
                        elapsed: result.elapsed, reusedChunks: result.reusedChunks,
                        revisionMessage: result.revision?.message
                    )
                }
            } catch {
                self?.finish(id) { job in
                    // 멈춤·취소는 사용자가 이미 상태를 바꿔 두었다.
                    guard job.status == .running else { return }
                    if case SubKoError.cancelled = error {
                        job.status = .cancelled
                    } else {
                        job.status = .failed
                        job.errorMessage = error.localizedDescription
                    }
                }
            }
        }
    }

    private func finish(_ id: UUID, _ change: (inout JobItem) -> Void) {
        update(id, change)
        runningID = nil
        runningTask = nil
        processNext()
    }

    /// 멈춘다. 끝난 구간의 결과는 남아 있어 이어서 할 수 있다.
    func pause(_ id: UUID) {
        update(id) { $0.status = .paused }
        if runningID == id { runningTask?.cancel() }
    }

    func cancel(_ id: UUID) {
        update(id) { $0.status = .cancelled }
        if runningID == id { runningTask?.cancel() }
    }

    func remove(_ id: UUID) {
        if runningID == id { runningTask?.cancel() }
        jobs.removeAll { $0.id == id }
        if selection == id { selection = jobs.first?.id }
        saveQueue()
    }

    /// 완료·실패·취소된 항목을 목록에서 지운다. 만들어진 자막 파일은 그대로 둔다.
    func clearFinished() {
        jobs.removeAll { [.done, .failed, .cancelled].contains($0.status) }
        if selectedJob == nil { selection = jobs.first?.id }
        saveQueue()
    }

    /// 목록을 통째로 비운다. 진행 중인 작업은 멈춘다. 자막 파일과 이어하기용 캐시는 그대로 둔다.
    func clearAll() {
        runningTask?.cancel()
        jobs.removeAll()
        selection = nil
        saveQueue()
    }

    func markReviewed(_ id: UUID, sentences: [Sentence]) {
        update(id) { job in
            let cues = KoreanReflow.buildCues(from: sentences, rules: job.options.rules)
            let report = QualityCheck.evaluate(cues, rules: job.options.rules)
            job.summary?.cueCount = report.cueCount
            job.summary?.readingSpeedCompliance = report.readingSpeedCompliance
            job.summary?.flaggedCount = report.flaggedCueCount + sentences.filter { !$0.flags.isEmpty }.count
            if sentences.contains(where: { $0.isRevised || $0.flags.contains(.contextMismatch) }) || job.summary?.revisionMessage != nil {
                job.summary?.revisionMessage = RevisionSummary(of: sentences).message
            }
        }
    }

    // MARK: 작업 기록

    /// 인식 결과와 번역 기록이 차지하는 용량(바이트). 인식 파일(모델)은 세지 않는다.
    func cacheSize() -> Int64 {
        let directory = JobStore.defaultRoot.appendingPathComponent("jobs")
        guard let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in files {
            total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
        return total
    }

    /// 작업 기록을 지운다. 만들어진 자막 파일과 인식 파일은 그대로 둔다. 진행 중에는 지우지 않는다.
    func clearCache() {
        guard !isBusy else { return }
        try? FileManager.default.removeItem(at: JobStore.defaultRoot.appendingPathComponent("jobs"))
        for index in jobs.indices {
            jobs[index].hasCachedRecognition = false
        }
        saveQueue()
    }

    // MARK: 키와 외부 앱

    func saveClaudeKey(_ key: String) {
        Keychain.save(key.trimmingCharacters(in: .whitespacesAndNewlines), account: Keychain.claudeAccount)
        claudeKeySaved = Keychain.read(Keychain.claudeAccount) != nil
    }

    static let players: [(name: String, bundleID: String)] = [("IINA", "com.colliderli.iina"), ("VLC", "org.videolan.vlc")]

    static func applicationURL(bundleID: String) -> URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
    }

    func open(_ job: JobItem, withBundleID bundleID: String) {
        guard let app = Self.applicationURL(bundleID: bundleID) else { return }
        NSWorkspace.shared.open([job.url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }

    func revealOutputs(_ job: JobItem) {
        let urls = job.outputs.map { URL(fileURLWithPath: $0) }
        NSWorkspace.shared.activateFileViewerSelecting(urls.isEmpty ? [job.url] : urls)
    }
}

enum Format {
    static func duration(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        if total >= 3600 { return "\(total / 3600)시간 \((total % 3600) / 60)분" }
        if total >= 60 { return "\(total / 60)분 \(total % 60)초" }
        return "\(max(total, 1))초"
    }

    static func remaining(_ seconds: Double?) -> String {
        guard let seconds, seconds > 1 else { return "" }
        return "약 \(duration(seconds)) 남음"
    }

    static func fileSize(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static func timestamp(_ seconds: Double) -> String {
        let total = Int(seconds)
        return total >= 3600
            ? String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
            : String(format: "%d:%02d", total / 60, total % 60)
    }
}
