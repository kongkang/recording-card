import Combine
import Foundation
import WatchConnectivity
import WatchKit
#if canImport(WatchRecorderCore)
import WatchRecorderCore
#endif
import WidgetKit

enum WatchRecordingTransition: Equatable {
    case idle
    case starting
    case stopping
}

/// 手表端总控枢纽：串联本地采集、音频后台会话、`WCSession` 指令/文件队列、以及表盘复杂功能同步。
@MainActor
final class WatchSessionSyncEngine: NSObject, ObservableObject {
    static let shared = WatchSessionSyncEngine()

    @Published private(set) var snapshot = WatchStatusSnapshot()
    @Published private(set) var slices: [WatchSliceDescriptor] = []
    @Published private(set) var isPhoneReachable = false
    @Published private(set) var isCompanionInstalled = true
    @Published private(set) var lastSyncNote: String?
    @Published private(set) var uiStyle: WatchUIStyle = .warmPaper
    @Published private(set) var recordingTransition: WatchRecordingTransition = .idle

    let keepAlive = WatchRuntimeKeepAlive()
    let captureEngine: WatchAudioCaptureEngine
    private let manifestStore: WatchManifestStore
    private let complicationStore = ComplicationStateStore()
    private var recentHandledCommandIds: [String] = []
    private var cancellables: Set<AnyCancellable> = []

    override private init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let rootDir = appSupport.appendingPathComponent("WatchRecorder", isDirectory: true)
        do {
            self.manifestStore = try WatchManifestStore(baseDirectory: rootDir)
        } catch {
            let fallback = FileManager.default.temporaryDirectory.appendingPathComponent("WatchRecorderFallback", isDirectory: true)
            self.manifestStore = try! WatchManifestStore(baseDirectory: fallback)
        }
        self.captureEngine = WatchAudioCaptureEngine(manifestStore: self.manifestStore)
        super.init()

        self.uiStyle = complicationStore.loadStyle()
        WKInterfaceDevice.current().isBatteryMonitoringEnabled = true
        self.captureEngine.isPhoneReachableProvider = { [weak self] in
            self?.isPhoneReachable ?? false
        }
        self.captureEngine.onSliceSealed = { [weak self] descriptor in
            self?.handleSealedSlice(descriptor)
        }
        self.captureEngine.onRecordingStateChanged = { [weak self] in
            self?.refreshSnapshotAndBroadcast(pushContext: true)
        }
        self.captureEngine.onDictationLevel = { requestId, level in
            guard WCSession.isSupported(),
                  WCSession.default.activationState == .activated,
                  WCSession.default.isReachable else { return }
            WCSession.default.sendMessage(
                [
                    "type": "dictationLevel",
                    "dictationId": requestId,
                    "level": Int(level),
                ],
                replyHandler: nil,
                errorHandler: nil
            )
        }
        self.keepAlive.$mode
            .sink { [weak self] _ in
                self?.refreshSnapshotAndBroadcast(pushContext: false)
            }
            .store(in: &cancellables)

        recoverLocalStorageOnLaunch()
        activateWatchSession()
        refreshSnapshotAndBroadcast(pushContext: false)
    }

    func toggleRecording() {
        guard recordingTransition == .idle else { return }
        if captureEngine.isRecording {
            WKInterfaceDevice.current().play(.stop)
            recordingTransition = .stopping
            Task { @MainActor in
                // 让「正在停止中…」至少渲染一帧并立即给出触感反馈
                await Task.yield()
                stopRecording()
            }
        } else {
            WKInterfaceDevice.current().play(.start)
            recordingTransition = .starting
            Task { @MainActor in
                await startRecording(sessionIdOverride: nil)
            }
        }
    }

    func startRecording(sessionIdOverride: String? = nil) async {
        recordingTransition = .starting
        defer {
            if recordingTransition == .starting {
                recordingTransition = .idle
            }
        }
        keepAlive.start()
        let started = await captureEngine.startRecording(sessionIdOverride: sessionIdOverride)
        if !started {
            keepAlive.stop()
            WKInterfaceDevice.current().play(.failure)
        } else {
            lastSyncNote = isPhoneReachable ? "录音中 · 切片将实时本地推回手机" : "离线录音中 · 切片先存手表"
            WKInterfaceDevice.current().play(.success)
        }
        refreshSnapshotAndBroadcast(pushContext: true)
    }

    func stopRecording() {
        recordingTransition = .stopping
        defer {
            recordingTransition = .idle
        }
        captureEngine.stopRecording()
        keepAlive.stop()
        flushPendingTransfers()
        refreshSnapshotAndBroadcast(pushContext: true)
    }

    func addMark() {
        if let offset = captureEngine.addMark() {
            WKInterfaceDevice.current().play(.click)
            let secs = offset / 1000
            lastSyncNote = "已打重点 @ \(secs)s"
            refreshSnapshotAndBroadcast(pushContext: false)
        }
    }

    func handleDeepLink(_ url: URL) {
        guard url.scheme?.lowercased() == "rcwatch" else { return }
        let action = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first(where: { $0.name == "action" })?
            .value
            ?? "toggle"
        switch action {
        case "start":
            Task { await startRecording(sessionIdOverride: nil) }
        case "stop":
            stopRecording()
        default:
            toggleRecording()
        }
    }

    func flushPendingTransfers() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated else { return }

        let activeSliceIds = Set(
            session.outstandingFileTransfers.compactMap { transfer in
                transfer.file.metadata?["sliceId"] as? String
            }
        )
        try? manifestStore.resetStaleTransferring(activeSliceIds: activeSliceIds)

        let pending = manifestStore.pendingEntries()
        var queued = 0
        for item in pending where item.transferState == .pending {
            let fileURL = manifestStore.fileURL(for: item)
            guard FileManager.default.fileExists(atPath: fileURL.path) else {
                try? manifestStore.markSyncedAndDeleteLocalAudio(sliceId: item.sliceId)
                continue
            }
            _ = session.transferFile(fileURL, metadata: item.toTransferMetadata())
            try? manifestStore.markTransferring(sliceId: item.sliceId)
            queued += 1
        }
        if queued > 0 {
            lastSyncNote = "已入队向手机本地传送 \(queued) 段切片"
        }
        reloadSlicesAndSnapshot()
    }

    private func recoverLocalStorageOnLaunch() {
        let activeSliceIds: Set<String>
        if WCSession.isSupported() && WCSession.default.activationState == .activated {
            activeSliceIds = Set(
                WCSession.default.outstandingFileTransfers.compactMap {
                    $0.file.metadata?["sliceId"] as? String
                }
            )
        } else {
            activeSliceIds = []
        }
        try? manifestStore.resetStaleTransferring(activeSliceIds: activeSliceIds)
        let recovered = (try? manifestStore.recoverOrphanedAudioFiles()) ?? []
        if !recovered.isEmpty {
            lastSyncNote = "启动恢复了 \(recovered.count) 段未传录音"
        }
        slices = manifestStore.allEntries()
    }

    private func activateWatchSession() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        session.activate()
    }

    private func handleSealedSlice(_ descriptor: WatchSliceDescriptor) {
        slices = manifestStore.allEntries()
        flushPendingTransfers()
        refreshSnapshotAndBroadcast(pushContext: true)
    }

    private func reloadSlicesAndSnapshot() {
        slices = manifestStore.allEntries()
        refreshSnapshotAndBroadcast(pushContext: false)
    }

    static var bundledAppVersionLabel: String {
        let info = Bundle.main.infoDictionary
        let name = (info?["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let build = (info?["CFBundleVersion"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if name.isEmpty && build.isEmpty { return "" }
        if build.isEmpty { return name }
        if name.isEmpty { return build }
        return "\(name) (\(build))"
    }

    private func refreshSnapshotAndBroadcast(pushContext: Bool) {
        let device = WKInterfaceDevice.current()
        let rawBattery = device.batteryLevel
        let batteryPercent = rawBattery >= 0 ? Int((rawBattery * 100).rounded()) : -1
        let isCharging = device.batteryState == .charging || device.batteryState == .full

        let pendingCount = manifestStore.pendingCount()
        let syncedCount = manifestStore.syncedCount()
        let nextSnapshot = WatchStatusSnapshot(
            isRecording: captureEngine.isRecording,
            activeSessionId: captureEngine.currentSessionId,
            recordingStartedAtMs: captureEngine.recordingStartedAtMs,
            elapsedSec: captureEngine.elapsedSec,
            currentSliceIndex: captureEngine.currentSliceIndex,
            pendingSliceCount: pendingCount,
            syncedSliceCount: syncedCount,
            batteryPercent: batteryPercent,
            isCharging: isCharging,
            freeDiskBytes: WatchAudioCaptureEngine.freeDiskBytes(),
            keepAliveMode: captureEngine.isRecording ? keepAlive.mode : .idle,
            updatedAtMs: Int64(Date().timeIntervalSince1970 * 1000),
            lastError: captureEngine.lastError ?? keepAlive.lastWarning,
            appVersion: Self.bundledAppVersionLabel
        )
        snapshot = nextSnapshot
        slices = manifestStore.allEntries()

        complicationStore.save(
            ComplicationDisplayState(
                isRecording: nextSnapshot.isRecording,
                startedAtMs: nextSnapshot.recordingStartedAtMs,
                pendingCount: nextSnapshot.pendingSliceCount,
                uiStyleId: uiStyle.rawValue,
                updatedAtMs: nextSnapshot.updatedAtMs
            )
        )
        WidgetCenter.shared.reloadAllTimelines()

        guard WCSession.isSupported(), WCSession.default.activationState == .activated else { return }
        var payload = nextSnapshot.toDictionary()
        payload[WatchConstants.uiStyleKey] = uiStyle.rawValue
        if WCSession.default.isReachable {
            WCSession.default.sendMessage(payload, replyHandler: nil, errorHandler: nil)
        }
        if pushContext {
            try? WCSession.default.updateApplicationContext(payload)
        }
    }

    func setLocalStyle(_ style: WatchUIStyle) {
        let resolved = WatchUIStyle.fromRawOrDefault(style.rawValue)
        let changed = (uiStyle != resolved)
        uiStyle = resolved
        complicationStore.saveStyle(resolved)
        complicationStore.save(
            ComplicationDisplayState(
                isRecording: snapshot.isRecording,
                startedAtMs: snapshot.recordingStartedAtMs,
                pendingCount: snapshot.pendingSliceCount,
                uiStyleId: resolved.rawValue,
                updatedAtMs: Int64(Date().timeIntervalSince1970 * 1000)
            )
        )
        WidgetCenter.shared.reloadAllTimelines()
        if changed {
            refreshSnapshotAndBroadcast(pushContext: false)
        }
    }

    private func registerCommandIfNew(_ commandId: String) -> Bool {
        if recentHandledCommandIds.contains(commandId) { return false }
        recentHandledCommandIds.append(commandId)
        if recentHandledCommandIds.count > 32 {
            recentHandledCommandIds.removeFirst(recentHandledCommandIds.count - 32)
        }
        return true
    }

    private func handleIncomingDictionary(_ dict: [String: Any]) {
        if let rawStyle = dict[WatchConstants.uiStyleKey] as? String {
            setLocalStyle(WatchUIStyle.fromRawOrDefault(rawStyle))
        }
        guard let cmd = WatchControlCommand.fromDictionary(dict) else { return }
        guard registerCommandIfNew(cmd.commandId) else { return }

        switch cmd.action {
        case .startRecording:
            Task {
                await startRecording(sessionIdOverride: cmd.sessionId)
            }
        case .stopRecording:
            stopRecording()
        case .addMark:
            addMark()
        case .requestStatus:
            refreshSnapshotAndBroadcast(pushContext: true)
        case .flushPending:
            flushPendingTransfers()
        case .ackSlice:
            if let sliceId = cmd.sliceId {
                try? manifestStore.markSyncedAndDeleteLocalAudio(sliceId: sliceId)
                lastSyncNote = "手机已完成转码确认并清理缓存"
                reloadSlicesAndSnapshot()
            }
        case .setStyle:
            setLocalStyle(WatchUIStyle.fromRawOrDefault(cmd.styleId))
        case .startDictation:
            let reqId = cmd.sessionId ?? cmd.commandId
            Task {
                _ = await captureEngine.beginDictationCapture(requestId: reqId)
            }
        case .stopDictation:
            let reqId = cmd.sessionId ?? cmd.commandId
            _ = captureEngine.finishDictationCapture(requestId: reqId)
        case .cancelDictation:
            captureEngine.cancelDictationCapture(requestId: cmd.sessionId)
        }
    }
}

extension WatchSessionSyncEngine: WCSessionDelegate {
    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: (any Error)?
    ) {
        let reachable = session.isReachable
        let installed = session.isCompanionAppInstalled
        let context = session.receivedApplicationContext
        Task { @MainActor in
            self.isPhoneReachable = reachable
            self.isCompanionInstalled = installed
            self.handleIncomingDictionary(context)
            if activationState == .activated {
                self.flushPendingTransfers()
                self.refreshSnapshotAndBroadcast(pushContext: true)
            }
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        Task { @MainActor in
            self.isPhoneReachable = reachable
            if reachable {
                self.flushPendingTransfers()
            }
            self.refreshSnapshotAndBroadcast(pushContext: false)
        }
    }

    nonisolated func sessionCompanionAppInstalledDidChange(_ session: WCSession) {
        let installed = session.isCompanionAppInstalled
        Task { @MainActor in
            self.isCompanionInstalled = installed
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        Task { @MainActor in
            self.handleIncomingDictionary(message)
        }
    }

    nonisolated func session(
        _ session: WCSession,
        didReceiveMessage message: [String: Any],
        replyHandler: @escaping ([String: Any]) -> Void
    ) {
        Task { @MainActor in
            if let cmd = WatchControlCommand.fromDictionary(message) {
                switch cmd.action {
                case .startDictation:
                    guard self.registerCommandIfNew(cmd.commandId) else {
                        replyHandler(["ok": true, "dictationId": cmd.sessionId ?? cmd.commandId])
                        return
                    }
                    WKInterfaceDevice.current().play(.start)
                    let reqId = cmd.sessionId ?? cmd.commandId
                    let res = await self.captureEngine.beginDictationCapture(requestId: reqId)
                    if !res.ok {
                        WKInterfaceDevice.current().play(.failure)
                    }
                    replyHandler([
                        "ok": res.ok,
                        "dictationId": reqId,
                        "isRecording": self.captureEngine.isRecording,
                        "error": res.error ?? "",
                    ])
                    return

                case .stopDictation:
                    guard self.registerCommandIfNew(cmd.commandId) else {
                        replyHandler(["ok": false, "error": "重复的停止指令"])
                        return
                    }
                    WKInterfaceDevice.current().play(.stop)
                    let reqId = cmd.sessionId ?? cmd.commandId
                    let res = self.captureEngine.finishDictationCapture(requestId: reqId)
                    if let data = res.data, !data.isEmpty {
                        if data.count <= 55_000 {
                            replyHandler([
                                "ok": true,
                                "dictationId": reqId,
                                "audioBase64": data.base64EncodedString(),
                                "format": "m4a",
                                "byteSize": data.count,
                            ])
                        } else {
                            let fileURL: URL
                            if let existing = res.fileURL {
                                fileURL = existing
                            } else {
                                let safeId = reqId.replacingOccurrences(of: "/", with: "_")
                                let tmp = FileManager.default.temporaryDirectory
                                    .appendingPathComponent("dictation_tx_\(safeId).m4a", isDirectory: false)
                                try? data.write(to: tmp, options: [.atomic])
                                fileURL = tmp
                            }
                            WCSession.default.transferFile(
                                fileURL,
                                metadata: [
                                    "kind": "dictation",
                                    "dictationId": reqId,
                                    "format": "m4a",
                                ]
                            )
                            replyHandler([
                                "ok": true,
                                "dictationId": reqId,
                                "pendingFileTransfer": true,
                                "byteSize": data.count,
                            ])
                        }
                    } else {
                        replyHandler([
                            "ok": false,
                            "dictationId": reqId,
                            "error": res.error ?? "手表未采集到有效语音",
                        ])
                    }
                    return

                case .cancelDictation:
                    _ = self.registerCommandIfNew(cmd.commandId)
                    self.captureEngine.cancelDictationCapture(requestId: cmd.sessionId)
                    replyHandler(["ok": true])
                    return

                default:
                    break
                }
            }
            self.handleIncomingDictionary(message)
            replyHandler(self.snapshot.toDictionary())
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        Task { @MainActor in
            self.handleIncomingDictionary(applicationContext)
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        Task { @MainActor in
            self.handleIncomingDictionary(userInfo)
        }
    }

    nonisolated func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: (any Error)?) {
        let kind = fileTransfer.file.metadata?["kind"] as? String
        if kind == "dictation" {
            let url = fileTransfer.file.fileURL
            try? FileManager.default.removeItem(at: url)
            return
        }
        let sliceId = fileTransfer.file.metadata?["sliceId"] as? String
        let errorText = error?.localizedDescription
        Task { @MainActor in
            guard let sliceId else { return }
            if let errorText {
                try? self.manifestStore.markFailed(sliceId: sliceId, error: errorText)
                self.lastSyncNote = "传送失败，稍后自动重试：\(errorText)"
            } else {
                // P0 零丢片铁律：WCSession 文件送达不代表 iPhone 已成功转码落盘，
                // 此处严禁删除本地 .m4a，仅标记 awaitingAck，必须等待 iPhone 发回 .ackSlice 后才删文件。
                try? self.manifestStore.markDeliveredPendingAck(sliceId: sliceId)
                self.lastSyncNote = "已本地送达手机，等待转码确认"
            }
            self.reloadSlicesAndSnapshot()
        }
    }
}
