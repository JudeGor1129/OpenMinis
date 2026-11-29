#if MINIS_MANUAL_SCROLL_DIAGNOSTICS
import Foundation
import QuartzCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

@MainActor
final class ManualScrollCapture: NSObject, ObservableObject {
    static let shared = ManualScrollCapture()
    @Published private(set) var isRecording = false
    @Published private(set) var report: ScrollCaptureReport?
    private var captureID: UInt64 = 0
    private var buffer: ScrollCaptureBuffer?
    private var displayLink: CADisplayLink?
    private var inactiveObservers: [NSObjectProtocol] = []

    private override init() { super.init() }

    @discardableResult
    func start() -> Bool {
        guard !isRecording, UIApplication.shared.applicationState == .active else { return false }
        captureID &+= 1
        buffer = ScrollCaptureBuffer(captureID: captureID, startedAt: CACurrentMediaTime())
        inactiveObservers = [UIApplication.willResignActiveNotification, UIScene.willDeactivateNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.stop(reason: .appInactive) }
            }
        }
        let link = CADisplayLink(target: self, selector: #selector(receiveFrame(_:)))
        displayLink = link
        isRecording = true
        // Do not set a preferred frame rate; record the callbacks iOS provides.
        link.add(to: .main, forMode: .common)
        return true
    }

    func stop(reason: ScrollCaptureStop = .manual) {
        guard let finished = buffer else { return }
        buffer = nil
        let stoppedAt = CACurrentMediaTime()
        displayLink?.invalidate()
        displayLink = nil
        for observer in inactiveObservers { NotificationCenter.default.removeObserver(observer) }
        inactiveObservers.removeAll()
        report = finished.finish(at: stoppedAt, reason: reason)
        isRecording = false
    }

    // This selector is also the build-time presence/absence marker.
    @objc(receiveScrollCaptureFrame:)
    private func receiveFrame(_ link: CADisplayLink) {
        guard link === displayLink else { return }
        let now = CACurrentMediaTime()
        if buffer?.hasExpired(at: now) == true {
            stop(reason: .timeLimit)
            return
        }
        buffer?.appendFrame(at: now, timestamp: link.timestamp, target: link.targetTimestamp)
    }

    func begin(_ probe: ScrollProbe, visibility: Int32) -> ScrollCaptureToken? {
        buffer?.begin(probe, at: CACurrentMediaTime(), visibility: visibility)
    }

    func end(_ token: ScrollCaptureToken) {
        buffer?.end(token, at: CACurrentMediaTime())
    }

    func badgeChanged(to state: Int32) {
        buffer?.recordBadgeChange(state: state, at: CACurrentMediaTime())
    }
}

enum LegacyScrollTrace {
    // SwiftUI may evaluate a body off main. This trace measures only main-thread
    // work, and must never queue an off-main evaluation onto the main actor.
    static func begin(_ probe: ScrollProbe, visibility: Int32 = -1) -> ScrollCaptureToken? {
        guard Thread.isMainThread else { return nil }
        return MainActor.assumeIsolated { ManualScrollCapture.shared.begin(probe, visibility: visibility) }
    }

    static func end(_ token: ScrollCaptureToken?) {
        guard let token, Thread.isMainThread else { return }
        MainActor.assumeIsolated { ManualScrollCapture.shared.end(token) }
    }

    static func measure<T>(_ probe: ScrollProbe, visibility: Int32 = -1, _ body: () -> T) -> T {
        let token = begin(probe, visibility: visibility)
        defer { end(token) }
        return body()
    }

    static func badgeChanged(to state: Int32) {
        guard Thread.isMainThread else { return }
        MainActor.assumeIsolated { ManualScrollCapture.shared.badgeChanged(to: state) }
    }
}

private struct ScrollCaptureChatVisibilityKey: EnvironmentKey {
    static let defaultValue: Int32 = -1
}

extension EnvironmentValues {
    var legacyTraceChatVisibility: Int32 {
        get { self[ScrollCaptureChatVisibilityKey.self] }
        set { self[ScrollCaptureChatVisibilityKey.self] = newValue }
    }
}

private struct ScrollCaptureDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        guard let bytes = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        data = bytes
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

@MainActor
struct ManualScrollDiagnosticsView: View {
    @ObservedObject private var capture = ManualScrollCapture.shared
    @Environment(\.dismiss) private var dismiss
    @State private var document: ScrollCaptureDocument?
    @State private var showExporter = false
    @State private var isPreparing = false
    @State private var statusMessage: String?

    var body: some View {
        MinisNavigationContainer {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text("从这里手动开始和停止。开始后回到列表试滑，再打开本页停止。单次最多 60 秒，切离 App 会自动停止。")
                        .foregroundStyle(.secondary)
                    Text(capture.isRecording ? "采样中" : "未采样")
                        .font(.headline)
                    if capture.isRecording {
                        Button("停止采样") { capture.stop() }
                            .buttonStyle(.borderedProminent)
                    } else {
                        Button("开始采样") {
                            if capture.start() { dismiss() }
                            else { statusMessage = "Minis 须在前台才能开始采样。" }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isPreparing)
                        if let report = capture.report {
                            Text("上一段：\(report.frames.count) 次帧回调、\(report.intervals.count) 条埋点耗时")
                                .font(.subheadline)
                            Button("导出 JSON 到文件") { prepareExport(report) }
                                .buttonStyle(.bordered)
                                .disabled(isPreparing)
                        }
                    }
                    Text("帧回调间隔不等于 GPU 实际呈现帧时。报告不含聊天正文或会话标识，只有主动导出才保存文件。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if let statusMessage { Text(statusMessage).font(.footnote).foregroundStyle(.secondary) }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationTitle("滑动诊断")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("完成") { dismiss() } }
            }
            .fileExporter(isPresented: $showExporter, document: document, contentType: .json,
                          defaultFilename: "Minis-SlideTrace") { result in
                document = nil
                switch result {
                case .success: statusMessage = "报告已保存。"
                case .failure: statusMessage = "未能保存报告，可重试导出。"
                }
            }
        }
    }

    private func prepareExport(_ report: ScrollCaptureReport) {
        guard !capture.isRecording, !isPreparing else { return }
        isPreparing = true
        statusMessage = nil
        Task { @MainActor in
            defer { isPreparing = false }
            do {
                let data = try await Task.detached(priority: .utility) {
                    try JSONEncoder().encode(report)
                }.value
                document = ScrollCaptureDocument(data: data)
                showExporter = true
            } catch {
                statusMessage = "无法生成报告，可重试导出。"
            }
        }
    }
}
#endif
