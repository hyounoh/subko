import SwiftUI
import SubKoCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// 창이 뜨기 전에 도착하는 파일 열기 요청도 받을 수 있도록, 모델을 여기서 처음부터 갖고 있는다.
    let model = AppModel()

    /// Finder의 "다음으로 열기"나 Dock 아이콘에 끌어다 놓은 파일을 받는다.
    /// SwiftUI 앱에서는 `application(_:open:)`이 델리게이트로 전달되지 않으므로, 파일 열기 Apple Event를 직접 받는다.
    override init() {
        super.init()
        registerOpenHandler()
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // AppKit이 기본 핸들러를 다시 설치하는 경우에 대비해 한 번 더 등록한다.
        registerOpenHandler()
    }

    private func registerOpenHandler() {
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(handleOpenDocuments(_:reply:)),
            forEventClass: AEEventClass(kCoreEventClass), andEventID: AEEventID(kAEOpenDocuments)
        )
    }

    @objc private func handleOpenDocuments(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let list = event.paramDescriptor(forKeyword: keyDirectObject) else { return }
        var urls: [URL] = []
        let count = list.numberOfItems
        if count == 0, let url = Self.fileURL(from: list) {
            urls.append(url)
        } else if count > 0 {
            for index in 1...count {
                if let item = list.atIndex(index), let url = Self.fileURL(from: item) {
                    urls.append(url)
                }
            }
        }
        model.add(urls: urls)
    }

    private static func fileURL(from descriptor: NSAppleEventDescriptor) -> URL? {
        guard let data = descriptor.coerce(toDescriptorType: typeFileURL)?.data else { return nil }
        return URL(dataRepresentation: data, relativeTo: nil)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
struct SubKoApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    private var model: AppModel { delegate.model }

    var body: some Scene {
        Window("SubKo", id: "main") {
            ContentView()
                .environmentObject(model)
                .frame(minWidth: 860, minHeight: 560)
                .onOpenURL { model.add(urls: [$0]) }
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("파일 열기…") { openPanel() }
                    .keyboardShortcut("o")
                Button("모두 시작") { model.startAllReady() }
                    .keyboardShortcut("r")
            }
        }

        Settings {
            SettingsView()
                .environmentObject(model)
        }
    }

    private func openPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.message = "한국어 자막을 만들 일본어 영상을 고르세요."
        if panel.runModal() == .OK {
            model.add(urls: panel.urls)
        }
    }
}
