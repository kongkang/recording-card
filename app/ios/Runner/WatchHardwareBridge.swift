import Flutter
import Foundation
import WatchConnectivity
#if canImport(WatchRecorderCore)
import WatchRecorderCore
#endif

/// 独立硬件级「Apple Watch」原生桥接：
/// - 在主工程 `Runner` 内激活 `WCSession.default`（同一套软件，`WKCompanionAppBundleIdentifier = com.reai.recordingcard`）；
/// - 向下与 `WatchSessionSyncEngine`（watchOS）双向同步录/停/打点指令与状态快照；
/// - 接收 `.m4a` 切片后立即在本地经 `WatchAudioSliceTranscoder` 转码为 `16kHz / 16-bit / Mono PCM WAV`，
///   写入持久化待入库队列，触发 `onWatchSliceReady` 给 Dart `AppStore.ingestLiveSlice`。
final class WatchHardwareBridge: NSObject, WCSessionDelegate {
    static let shared = WatchHardwareBridge()
    private static let channelName = "com.reai.recordingcard/watch"

    private var channel: FlutterMethodChannel?
    private let stateLock = NSLock()
    private let fileQueue = DispatchQueue(label: "com.reai.recordingcard.watch.files", qos: .userInitiated)

    private var latestSnapshot: WatchStatusSnapshot?
    private var pendingSlices: [PendingWatchSlice] = []
    private var lastWatchContactAtMs: Int64 = 0
    private var currentUiStyleId: String = WatchUIStyle.warmPaper.rawValue
    private var pendingDictationTransfers: [String: (Result<(Data, Int64), Error>) -> Void] = [:]

    private struct PendingWatchSlice: Codable, Equatable {
        let sliceId: String
        let sessionId: String
        let sliceIndex: Int
        let startAtMs: Int64
        let durationMs: Int64
        let wavPath: String
        let gapCount: Int
        let isFinal: Bool
        let offlineRecorded: Bool
        let marksOffsetMs: [Int64]

        private enum CodingKeys: String, CodingKey {
            case sliceId
            case sessionId
            case sliceIndex
            case startAtMs
            case durationMs
            case wavPath
            case gapCount
            case isFinal
            case offlineRecorded
            case marksOffsetMs
        }

        init(
            sliceId: String,
            sessionId: String,
            sliceIndex: Int,
            startAtMs: Int64,
            durationMs: Int64,
            wavPath: String,
            gapCount: Int,
            isFinal: Bool,
            offlineRecorded: Bool = true,
            marksOffsetMs: [Int64]
        ) {
            self.sliceId = sliceId
            self.sessionId = sessionId
            self.sliceIndex = sliceIndex
            self.startAtMs = startAtMs
            self.durationMs = durationMs
            self.wavPath = wavPath
            self.gapCount = gapCount
            self.isFinal = isFinal
            self.offlineRecorded = offlineRecorded
            self.marksOffsetMs = marksOffsetMs
        }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.sliceId = try c.decode(String.self, forKey: .sliceId)
            self.sessionId = try c.decode(String.self, forKey: .sessionId)
            self.sliceIndex = try c.decode(Int.self, forKey: .sliceIndex)
            self.startAtMs = try c.decode(Int64.self, forKey: .startAtMs)
            self.durationMs = try c.decode(Int64.self, forKey: .durationMs)
            self.wavPath = try c.decode(String.self, forKey: .wavPath)
            self.gapCount = try c.decodeIfPresent(Int.self, forKey: .gapCount) ?? 0
            self.isFinal = try c.decodeIfPresent(Bool.self, forKey: .isFinal) ?? false
            self.offlineRecorded = try c.decodeIfPresent(Bool.self, forKey: .offlineRecorded) ?? true
            self.marksOffsetMs = try c.decodeIfPresent([Int64].self, forKey: .marksOffsetMs) ?? []
        }

        func toDictionary() -> [String: Any] {
            [
                "sliceId": sliceId,
                "sessionId": sessionId,
                "sliceIndex": sliceIndex,
                "startAtMs": NSNumber(value: startAtMs),
                "durationMs": NSNumber(value: durationMs),
                "wavPath": wavPath,
                "gapCount": gapCount,
                "isFinal": isFinal,
                "offlineRecorded": offlineRecorded,
                "marksMs": marksOffsetMs.map { NSNumber(value: $0) },
            ]
        }
    }

    private override init() {
        let savedRaw = UserDefaults(suiteName: WatchConstants.appGroupId)?
            .string(forKey: WatchConstants.uiStyleKey)
        self.currentUiStyleId = WatchUIStyle.fromRawOrDefault(savedRaw).rawValue
        super.init()
        loadPendingQueue()
    }

    func register(with messenger: FlutterBinaryMessenger) {
        let ch = FlutterMethodChannel(name: Self.channelName, binaryMessenger: messenger)
        ch.setMethodCallHandler { [weak self] call, result in
            self?.handle(call, result: result)
        }
        channel = ch
        activateSessionIfSupported()
    }

    func activateSessionIfSupported() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        if session.delegate !== self {
            session.delegate = self
        }
        if session.activationState != .activated {
            session.activate()
        }
        if WCSession.isSupported() && WCSession.default.isReachable {
            noteWatchContact()
        }
        if let cached = WatchStatusSnapshot.fromDictionary(session.receivedApplicationContext) {
            stateLock.lock()
            latestSnapshot = cached
            if lastWatchContactAtMs == 0 && cached.updatedAtMs > 0 {
                lastWatchContactAtMs = cached.updatedAtMs
            }
            stateLock.unlock()
        }
    }

    private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        activateSessionIfSupported()
        switch call.method {
        case "status":
            if WCSession.isSupported() && WCSession.default.isReachable {
                noteWatchContact()
                sendCommandToWatch(WatchControlCommand(action: .requestStatus), pushContext: false)
            }
            result(currentStatusDictionary())

        case "startRecording":
            let args = call.arguments as? [String: Any]
            let sessionId = args?["sessionId"] as? String
            startWatchRecording(sessionId: sessionId, result: result)

        case "stopRecording":
            let cmd = WatchControlCommand(action: .stopRecording)
            sendCommandToWatch(cmd, pushContext: true)
            applyOptimisticStopRecording()
            result(currentStatusDictionary())

        case "addMark":
            let cmd = WatchControlCommand(action: .addMark)
            sendCommandToWatch(cmd, pushContext: false)
            result(true)

        case "flushPending":
            let cmd = WatchControlCommand(action: .flushPending)
            sendCommandToWatch(cmd, pushContext: false)
            emitPendingSlicesToDart()
            result(currentStatusDictionary())

        case "drainPendingSlices":
            result(snapshotPendingDictionaries())

        case "ackConsumedSlice":
            let args = call.arguments as? [String: Any]
            guard let sliceId = args?["sliceId"] as? String, !sliceId.isEmpty else {
                result(false)
                return
            }
            removePendingSlice(sliceId: sliceId)
            result(true)

        case "setUiStyle":
            let args = call.arguments as? [String: Any]
            let style = WatchUIStyle.fromRawOrDefault(args?["styleId"] as? String)
            applyAndBroadcastUiStyle(style.rawValue)
            result(true)

        case "startWatchDictation":
            let args = call.arguments as? [String: Any]
            let requestId = (args?["requestId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedId = (requestId?.isEmpty == false) ? requestId! : UUID().uuidString
            startWatchDictation(requestId: resolvedId, result: result)

        case "stopWatchDictation":
            let args = call.arguments as? [String: Any]
            let requestId = (args?["requestId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            stopWatchDictation(requestId: requestId, result: result)

        case "cancelWatchDictation":
            let args = call.arguments as? [String: Any]
            let requestId = args?["requestId"] as? String
            cancelWatchDictation(requestId: requestId, result: result)

        default:
            result(FlutterMethodNotImplemented)
        }
    }

    private func applyAndBroadcastUiStyle(_ styleId: String) {
        let canonical = WatchUIStyle.fromRawOrDefault(styleId).rawValue
        stateLock.lock()
        currentUiStyleId = canonical
        stateLock.unlock()
        UserDefaults(suiteName: WatchConstants.appGroupId)?
            .set(canonical, forKey: WatchConstants.uiStyleKey)
        sendCommandToWatch(
            WatchControlCommand(action: .setStyle, styleId: canonical),
            pushContext: true
        )
        emitStatusChanged()
    }

    private func startWatchRecording(sessionId: String?, result: @escaping FlutterResult) {
        guard WCSession.isSupported() else {
            result(FlutterError(code: "watch_unsupported", message: "当前设备不支持 Apple Watch 协同", details: nil))
            return
        }
        let session = WCSession.default
        guard session.isPaired, session.isWatchAppInstalled else {
            result(FlutterError(code: "watch_not_ready", message: "未检测到已配对且已安装「录音卡手表」的 Apple Watch", details: nil))
            return
        }

        let trimmedSid = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedSessionId = (trimmedSid?.isEmpty == false) ? trimmedSid! : Self.makeSessionId()
        let cmd = WatchControlCommand(action: .startRecording, sessionId: resolvedSessionId)
        sendCommandToWatch(cmd, pushContext: true)
        applyOptimisticStartRecording(sessionId: resolvedSessionId)

        if session.isReachable {
            noteWatchContact()
        }
        // 指令已通过 sendMessage / updateApplicationContext / transferUserInfo 可靠排队投递，
        // 严禁伪造 HKWorkoutConfiguration 调用 startWatchApp（违反 App Review 2.5.4 / 5.1.3）。
        result(currentStatusDictionary())
    }

    // MARK: - 键盘按需手表短句听写（不触碰手机麦克风）

    private func startWatchDictation(requestId: String, result: @escaping FlutterResult) {
        guard WCSession.isSupported() else {
            result(["ok": false, "error": "当前设备不支持 Apple Watch 协同"])
            return
        }
        let session = WCSession.default
        guard session.activationState == .activated,
              session.isPaired,
              session.isWatchAppInstalled,
              session.isReachable else {
            result(["ok": false, "error": "手表未唤醒或暂不可达"])
            return
        }

        let lock = NSLock()
        var completed = false
        let finishOnce: ([String: Any]) -> Void = { payload in
            lock.lock()
            let alreadyDone = completed
            completed = true
            lock.unlock()
            guard !alreadyDone else { return }
            DispatchQueue.main.async {
                result(payload)
            }
        }

        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 4.0) {
            finishOnce(["ok": false, "error": "手表响应超时，请抬腕点亮手表再试"])
        }

        let payload = WatchControlCommand(action: .startDictation, sessionId: requestId).toDictionary()
        session.sendMessage(
            payload,
            replyHandler: { [weak self] reply in
                self?.noteWatchContact()
                let ok = (reply["ok"] as? Bool) ?? false
                let err = (reply["error"] as? String) ?? ""
                finishOnce([
                    "ok": ok,
                    "dictationId": (reply["dictationId"] as? String) ?? requestId,
                    "error": err,
                ])
            },
            errorHandler: { error in
                finishOnce([
                    "ok": false,
                    "error": "手表通信失败：\(error.localizedDescription)",
                ])
            }
        )
    }

    private func stopWatchDictation(requestId: String, result: @escaping FlutterResult) {
        guard WCSession.isSupported() else {
            result(["ok": false, "error": "当前设备不支持 Apple Watch 协同"])
            return
        }
        let session = WCSession.default
        guard session.activationState == .activated, session.isReachable else {
            result(["ok": false, "error": "手表连接已断开"])
            return
        }

        let lock = NSLock()
        var completed = false
        let finishOnce: ([String: Any]) -> Void = { [weak self] payload in
            lock.lock()
            let alreadyDone = completed
            completed = true
            lock.unlock()
            guard !alreadyDone else { return }
            if let self, !requestId.isEmpty {
                self.stateLock.lock()
                self.pendingDictationTransfers.removeValue(forKey: requestId)
                self.stateLock.unlock()
            }
            DispatchQueue.main.async {
                result(payload)
            }
        }

        let payload = WatchControlCommand(action: .stopDictation, sessionId: requestId).toDictionary()
        session.sendMessage(
            payload,
            replyHandler: { [weak self] reply in
                guard let self else {
                    finishOnce(["ok": false, "error": "手表桥已释放"])
                    return
                }
                self.noteWatchContact()
                let ok = (reply["ok"] as? Bool) ?? false
                guard ok else {
                    let err = (reply["error"] as? String) ?? "手表未采集到有效语音"
                    finishOnce(["ok": false, "error": err])
                    return
                }

                if let b64 = reply["audioBase64"] as? String,
                   !b64.isEmpty,
                   let m4aData = Data(base64Encoded: b64) {
                    self.fileQueue.async {
                        do {
                            let (pcmData, durationMs) = try Self.transcodeDictationM4aDataToPcm16(
                                data: m4aData,
                                requestId: requestId
                            )
                            finishOnce([
                                "ok": true,
                                "pcm": FlutterStandardTypedData(bytes: pcmData),
                                "sampleRate": 16000,
                                "durationMs": durationMs,
                            ])
                        } catch {
                            finishOnce([
                                "ok": false,
                                "error": "手表音频解码失败：\(error.localizedDescription)",
                            ])
                        }
                    }
                    return
                }

                if (reply["pendingFileTransfer"] as? Bool) == true {
                    self.stateLock.lock()
                    self.pendingDictationTransfers[requestId] = { outcome in
                        switch outcome {
                        case .success(let (pcmData, durationMs)):
                            finishOnce([
                                "ok": true,
                                "pcm": FlutterStandardTypedData(bytes: pcmData),
                                "sampleRate": 16000,
                                "durationMs": durationMs,
                            ])
                        case .failure(let error):
                            finishOnce([
                                "ok": false,
                                "error": "手表长句回传失败：\(error.localizedDescription)",
                            ])
                        }
                    }
                    self.stateLock.unlock()

                    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 8.0) {
                        finishOnce(["ok": false, "error": "手表长句回传超时，请重试"])
                    }
                    return
                }

                finishOnce([
                    "ok": false,
                    "error": (reply["error"] as? String) ?? "手表未返回语音数据",
                ])
            },
            errorHandler: { error in
                finishOnce([
                    "ok": false,
                    "error": "手表音频回传失败：\(error.localizedDescription)",
                ])
            }
        )
    }

    private func cancelWatchDictation(requestId: String?, result: @escaping FlutterResult) {
        if let requestId, !requestId.isEmpty {
            stateLock.lock()
            pendingDictationTransfers.removeValue(forKey: requestId)
            stateLock.unlock()
        }
        if WCSession.isSupported() {
            let session = WCSession.default
            if session.activationState == .activated, session.isReachable {
                let payload = WatchControlCommand(action: .cancelDictation, sessionId: requestId).toDictionary()
                session.sendMessage(payload, replyHandler: nil, errorHandler: nil)
            }
        }
        result(true)
    }

    private func handleReceivedDictationFile(_ file: WCSessionFile, meta: [String: Any]) {
        let dictationId = (meta["dictationId"] as? String) ?? ""
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory
        let safeId = (dictationId.isEmpty ? UUID().uuidString : dictationId)
            .replacingOccurrences(of: "/", with: "_")
        let stagedM4a = tempDir.appendingPathComponent("watch_dictation_in_\(safeId).m4a", isDirectory: false)
        do {
            if fm.fileExists(atPath: stagedM4a.path) {
                try fm.removeItem(at: stagedM4a)
            }
            try fm.copyItem(at: file.fileURL, to: stagedM4a)
        } catch {
            stateLock.lock()
            let cb = pendingDictationTransfers.removeValue(forKey: dictationId)
            stateLock.unlock()
            cb?(.failure(error))
            return
        }

        fileQueue.async { [weak self] in
            defer { try? fm.removeItem(at: stagedM4a) }
            do {
                let outcome = try Self.transcodeDictationM4aFileToPcm16(
                    sourceURL: stagedM4a,
                    requestId: safeId
                )
                self?.stateLock.lock()
                let cb = self?.pendingDictationTransfers.removeValue(forKey: dictationId)
                self?.stateLock.unlock()
                cb?(.success(outcome))
            } catch {
                self?.stateLock.lock()
                let cb = self?.pendingDictationTransfers.removeValue(forKey: dictationId)
                self?.stateLock.unlock()
                cb?(.failure(error))
            }
        }
    }

    private static func transcodeDictationM4aDataToPcm16(
        data: Data,
        requestId: String
    ) throws -> (Data, Int64) {
        let fm = FileManager.default
        let safeId = requestId.replacingOccurrences(of: "/", with: "_")
        let m4aURL = fm.temporaryDirectory.appendingPathComponent("watch_dictation_\(safeId).m4a", isDirectory: false)
        try? fm.removeItem(at: m4aURL)
        try data.write(to: m4aURL, options: [.atomic])
        defer { try? fm.removeItem(at: m4aURL) }
        return try transcodeDictationM4aFileToPcm16(sourceURL: m4aURL, requestId: safeId)
    }

    private static func transcodeDictationM4aFileToPcm16(
        sourceURL: URL,
        requestId: String
    ) throws -> (Data, Int64) {
        let fm = FileManager.default
        let safeId = requestId.replacingOccurrences(of: "/", with: "_")
        let wavURL = fm.temporaryDirectory.appendingPathComponent("watch_dictation_\(safeId).wav", isDirectory: false)
        try? fm.removeItem(at: wavURL)
        defer { try? fm.removeItem(at: wavURL) }

        let durationMs = try WatchAudioSliceTranscoder.transcodeTo16kMonoWav(
            sourceURL: sourceURL,
            destinationURL: wavURL
        )
        let wavData = try Data(contentsOf: wavURL)
        let headerSize = WavFileCodec.headerByteCount
        guard wavData.count > headerSize else {
            throw NSError(
                domain: "RCWatchDictation",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "手表语音转码结果为空"]
            )
        }
        let pcmData = wavData.subdata(in: headerSize..<wavData.count)
        return (pcmData, max(1, durationMs))
    }

    private func sendCommandToWatch(_ command: WatchControlCommand, pushContext: Bool) {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated else { return }
        stateLock.lock()
        let styleId = currentUiStyleId
        stateLock.unlock()
        var payload = command.toDictionary()
        payload[WatchConstants.uiStyleKey] = styleId
        if pushContext {
            var merged = session.applicationContext
            for (key, value) in payload {
                merged[key] = value
            }
            try? session.updateApplicationContext(merged)
        }
        if session.isReachable {
            session.sendMessage(
                payload,
                replyHandler: { [weak self] reply in
                    self?.noteWatchContact()
                    self?.ingestStatusDictionary(reply)
                },
                errorHandler: { _ in
                    guard command.action != .requestStatus,
                          WCSession.isSupported(),
                          WCSession.default.activationState == .activated else { return }
                    WCSession.default.transferUserInfo(payload)
                }
            )
        } else if command.action != .requestStatus {
            session.transferUserInfo(payload)
        }
    }

    private func noteWatchContact() {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        stateLock.lock()
        if nowMs > lastWatchContactAtMs {
            lastWatchContactAtMs = nowMs
        }
        stateLock.unlock()
    }

    private func applyOptimisticStartRecording(sessionId: String) {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        stateLock.lock()
        let prev = latestSnapshot
        if !(prev?.isRecording ?? false) {
            latestSnapshot = WatchStatusSnapshot(
                isRecording: true,
                activeSessionId: sessionId,
                recordingStartedAtMs: nowMs,
                elapsedSec: 0,
                currentSliceIndex: 0,
                pendingSliceCount: prev?.pendingSliceCount ?? 0,
                syncedSliceCount: prev?.syncedSliceCount ?? 0,
                batteryPercent: prev?.batteryPercent ?? -1,
                isCharging: prev?.isCharging ?? false,
                freeDiskBytes: prev?.freeDiskBytes ?? 0,
                keepAliveMode: prev?.keepAliveMode ?? .idle,
                updatedAtMs: nowMs,
                lastError: nil,
                appVersion: prev?.appVersion ?? ""
            )
        }
        stateLock.unlock()
    }

    private func applyOptimisticStopRecording() {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        stateLock.lock()
        let prev = latestSnapshot
        latestSnapshot = WatchStatusSnapshot(
            isRecording: false,
            activeSessionId: nil,
            recordingStartedAtMs: nil,
            elapsedSec: 0,
            currentSliceIndex: 0,
            pendingSliceCount: prev?.pendingSliceCount ?? 0,
            syncedSliceCount: prev?.syncedSliceCount ?? 0,
            batteryPercent: prev?.batteryPercent ?? -1,
            isCharging: prev?.isCharging ?? false,
            freeDiskBytes: prev?.freeDiskBytes ?? 0,
            keepAliveMode: .idle,
            updatedAtMs: nowMs,
            lastError: prev?.lastError,
            appVersion: prev?.appVersion ?? ""
        )
        stateLock.unlock()
    }

    private static func makeSessionId() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMddHHmmss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return "watch-\(formatter.string(from: Date()))"
    }

    private func sendSliceAckToWatch(sliceId: String, sessionId: String) {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated else { return }
        let ack = WatchControlCommand(action: .ackSlice, sessionId: sessionId, sliceId: sliceId).toDictionary()
        if session.isReachable {
            session.sendMessage(ack, replyHandler: nil) { _ in
                guard WCSession.isSupported(),
                      WCSession.default.activationState == .activated else { return }
                WCSession.default.transferUserInfo(ack)
            }
        } else {
            session.transferUserInfo(ack)
        }
    }

    private func currentStatusDictionary() -> [String: Any] {
        let supported = WCSession.isSupported()
        let session = supported ? WCSession.default : nil
        stateLock.lock()
        let snap = latestSnapshot
        let localPending = pendingSlices.count
        let contactMs = lastWatchContactAtMs
        let uiStyleId = currentUiStyleId
        stateLock.unlock()

        var out: [String: Any] = [
            "supported": supported,
            "paired": session?.isPaired ?? false,
            "watchAppInstalled": session?.isWatchAppInstalled ?? false,
            "reachable": session?.isReachable ?? false,
            "isRecording": snap?.isRecording ?? false,
            "elapsedSec": snap?.elapsedSec ?? 0,
            "currentSliceIndex": snap?.currentSliceIndex ?? 0,
            "pendingSliceCount": (snap?.pendingSliceCount ?? 0) + localPending,
            "syncedSliceCount": snap?.syncedSliceCount ?? 0,
            "batteryPercent": snap?.batteryPercent ?? -1,
            "isCharging": snap?.isCharging ?? false,
            "freeDiskBytes": NSNumber(value: snap?.freeDiskBytes ?? 0),
            "keepAliveMode": snap?.keepAliveMode.rawValue ?? WatchKeepAliveMode.idle.rawValue,
            "snapshotUpdatedAtMs": NSNumber(value: snap?.updatedAtMs ?? 0),
            "lastWatchContactAtMs": NSNumber(value: contactMs),
            WatchConstants.uiStyleKey: uiStyleId,
        ]
        if let activeSessionId = snap?.activeSessionId {
            out["activeSessionId"] = activeSessionId
        }
        if let startedAtMs = snap?.recordingStartedAtMs {
            out["recordingStartedAtMs"] = NSNumber(value: startedAtMs)
        }
        if let lastError = snap?.lastError {
            out["lastError"] = lastError
        }
        if let appVersion = snap?.appVersion, !appVersion.isEmpty {
            out["watchAppVersion"] = appVersion
        }
        return out
    }

    private func ingestStatusDictionary(_ dict: [String: Any]) {
        guard let snap = WatchStatusSnapshot.fromDictionary(dict) else { return }
        stateLock.lock()
        let shouldAccept = (latestSnapshot == nil) || (snap.updatedAtMs >= (latestSnapshot?.updatedAtMs ?? 0))
        if shouldAccept {
            latestSnapshot = snap
        }
        stateLock.unlock()
        if shouldAccept {
            emitStatusChanged()
        }
    }

    private func emitStatusChanged() {
        let payload = currentStatusDictionary()
        DispatchQueue.main.async { [weak self] in
            self?.channel?.invokeMethod("onWatchStatusChanged", arguments: payload)
        }
    }

    private func emitPendingSlicesToDart() {
        let items = snapshotPendingDictionaries()
        guard !items.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in
            for item in items {
                self?.channel?.invokeMethod("onWatchSliceReady", arguments: item)
            }
        }
    }

    // MARK: - 切片落盘与待入库持久化队列

    private static func slicesDirectoryURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("watch_slices", isDirectory: true)
    }

    private static func queueManifestURL() -> URL {
        slicesDirectoryURL().appendingPathComponent("pending_ingest.json", isDirectory: false)
    }

    private func loadPendingQueue() {
        let url = Self.queueManifestURL()
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([PendingWatchSlice].self, from: data) else {
            return
        }
        let existing = decoded.filter { FileManager.default.fileExists(atPath: $0.wavPath) }
        stateLock.lock()
        pendingSlices = existing
        stateLock.unlock()
        if existing.count != decoded.count {
            persistPendingQueueLockedOrUnlocked()
        }
    }

    private func snapshotPendingDictionaries() -> [[String: Any]] {
        stateLock.lock()
        let copy = pendingSlices.sorted { $0.startAtMs < $1.startAtMs }
        stateLock.unlock()
        return copy.map { $0.toDictionary() }
    }

    private func upsertPendingSlice(_ slice: PendingWatchSlice) {
        stateLock.lock()
        if let idx = pendingSlices.firstIndex(where: { $0.sliceId == slice.sliceId }) {
            pendingSlices[idx] = slice
        } else {
            pendingSlices.append(slice)
            pendingSlices.sort { $0.startAtMs < $1.startAtMs }
        }
        let encoded = try? JSONEncoder().encode(pendingSlices)
        stateLock.unlock()

        writePendingData(encoded)
    }

    private func removePendingSlice(sliceId: String) {
        stateLock.lock()
        pendingSlices.removeAll { $0.sliceId == sliceId }
        let encoded = try? JSONEncoder().encode(pendingSlices)
        stateLock.unlock()

        writePendingData(encoded)
        emitStatusChanged()
    }

    private func persistPendingQueueLockedOrUnlocked() {
        stateLock.lock()
        let encoded = try? JSONEncoder().encode(pendingSlices)
        stateLock.unlock()
        writePendingData(encoded)
    }

    private func writePendingData(_ data: Data?) {
        guard let data else { return }
        let dir = Self.slicesDirectoryURL()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: Self.queueManifestURL(), options: [.atomic])
    }

    // MARK: - WCSessionDelegate

    func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: (any Error)?
    ) {
        if activationState == .activated {
            stateLock.lock()
            let styleId = currentUiStyleId
            stateLock.unlock()
            if (session.applicationContext[WatchConstants.uiStyleKey] as? String) != styleId {
                var merged = session.applicationContext
                merged[WatchConstants.uiStyleKey] = styleId
                try? session.updateApplicationContext(merged)
            }
        }
        if session.isReachable {
            noteWatchContact()
        }
        if let snap = WatchStatusSnapshot.fromDictionary(session.receivedApplicationContext) {
            ingestStatusDictionary(snap.toDictionary())
        } else {
            emitStatusChanged()
        }
    }

    func sessionDidBecomeInactive(_ session: WCSession) {
        emitStatusChanged()
    }

    func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
        emitStatusChanged()
    }

    func sessionWatchStateDidChange(_ session: WCSession) {
        emitStatusChanged()
    }

    func sessionReachabilityDidChange(_ session: WCSession) {
        if session.isReachable {
            noteWatchContact()
            sendCommandToWatch(WatchControlCommand(action: .requestStatus), pushContext: false)
        }
        emitStatusChanged()
    }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        noteWatchContact()
        if (message["type"] as? String) == "dictationLevel" {
            let level = (message["level"] as? NSNumber)?.intValue ?? 0
            let dictationId = (message["dictationId"] as? String) ?? ""
            DispatchQueue.main.async { [weak self] in
                self?.channel?.invokeMethod(
                    "onWatchDictationLevel",
                    arguments: [
                        "type": "dictationLevel",
                        "dictationId": dictationId,
                        "level": level,
                    ]
                )
            }
            return
        }
        ingestStatusDictionary(message)
    }

    func session(
        _ session: WCSession,
        didReceiveMessage message: [String: Any],
        replyHandler: @escaping ([String: Any]) -> Void
    ) {
        noteWatchContact()
        if (message["type"] as? String) == "dictationLevel" {
            let level = (message["level"] as? NSNumber)?.intValue ?? 0
            let dictationId = (message["dictationId"] as? String) ?? ""
            DispatchQueue.main.async { [weak self] in
                self?.channel?.invokeMethod(
                    "onWatchDictationLevel",
                    arguments: [
                        "type": "dictationLevel",
                        "dictationId": dictationId,
                        "level": level,
                    ]
                )
            }
            replyHandler(["ok": true])
            return
        }
        ingestStatusDictionary(message)
        replyHandler(currentStatusDictionary())
    }

    func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        noteWatchContact()
        ingestStatusDictionary(applicationContext)
    }

    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        noteWatchContact()
        ingestStatusDictionary(userInfo)
    }

    func session(_ session: WCSession, didReceive file: WCSessionFile) {
        noteWatchContact()
        let meta = file.metadata ?? [:]
        if (meta["kind"] as? String) == "dictation" {
            handleReceivedDictationFile(file, meta: meta)
            return
        }
        let fm = FileManager.default
        let rootDir = Self.slicesDirectoryURL()
        let stagingDir = rootDir.appendingPathComponent("staging", isDirectory: true)
        try? fm.createDirectory(at: rootDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        let parsed = WatchSliceDescriptor.fromTransferMetadata(meta)
        let sliceId = parsed?.sliceId ?? UUID().uuidString
        let sessionId = parsed?.sessionId ?? "watch-unknown"
        let sliceIndex = parsed?.sliceIndex ?? 0
        let startAtMs = parsed?.startAtMs ?? Int64(Date().timeIntervalSince1970 * 1000)
        let declaredDurationMs = parsed?.durationMs ?? 0
        let marksOffsetMs = parsed?.marksOffsetMs ?? []
        let gapCount = parsed?.gapCount ?? 0
        let isFinal = (meta["isFinal"] as? Bool) ?? parsed?.isFinal ?? false
        let offlineRecorded = (meta["offlineRecorded"] as? Bool) ?? parsed?.offlineRecorded ?? true
        let wavName = parsed?.canonicalWavFileName ?? WavFileCodec.liveWatchWavFileName(
            sessionId: sessionId,
            sliceIndex: sliceIndex
        )

        // WCSession 在回调返回后即清理临时 file.fileURL，必须同步拷贝至 staging 目录。
        let stagedName = "\(sliceId)_\(file.fileURL.lastPathComponent)"
        let stagedURL = stagingDir.appendingPathComponent(stagedName, isDirectory: false)
        do {
            if fm.fileExists(atPath: stagedURL.path) {
                try fm.removeItem(at: stagedURL)
            }
            try fm.copyItem(at: file.fileURL, to: stagedURL)
        } catch {
            return
        }

        let wavURL = rootDir.appendingPathComponent(wavName, isDirectory: false)
        fileQueue.async { [weak self] in
            defer { try? fm.removeItem(at: stagedURL) }
            do {
                let transcodedMs = try WatchAudioSliceTranscoder.transcodeTo16kMonoWav(
                    sourceURL: stagedURL,
                    destinationURL: wavURL
                )
                let wavAttrs = try fm.attributesOfItem(atPath: wavURL.path)
                let wavBytes = (wavAttrs[.size] as? NSNumber)?.int64Value ?? 0
                guard wavBytes > Int64(WavFileCodec.headerByteCount) else {
                    try? fm.removeItem(at: wavURL)
                    throw NSError(
                        domain: "RCWatchTranscoder",
                        code: -5,
                        userInfo: [NSLocalizedDescriptionKey: "转码后 WAV 文件为空"]
                    )
                }
                let durationMs = declaredDurationMs > 0 ? declaredDurationMs : transcodedMs
                let entry = PendingWatchSlice(
                    sliceId: sliceId,
                    sessionId: sessionId,
                    sliceIndex: sliceIndex,
                    startAtMs: startAtMs,
                    durationMs: max(1, durationMs),
                    wavPath: wavURL.path,
                    gapCount: gapCount,
                    isFinal: isFinal,
                    offlineRecorded: offlineRecorded,
                    marksOffsetMs: marksOffsetMs
                )
                self?.upsertPendingSlice(entry)
                // 仅在 16kHz PCM WAV 成功落盘并写入 pending_ingest.json 后才回发 .ackSlice 通知手表删原始 .m4a
                self?.sendSliceAckToWatch(sliceId: sliceId, sessionId: sessionId)
                let payload = entry.toDictionary()
                DispatchQueue.main.async {
                    self?.channel?.invokeMethod("onWatchSliceReady", arguments: payload)
                }
                self?.emitStatusChanged()
            } catch {
                // 转码失败时保留上下文错误信息供界面提示，不写入损坏 WAV。
                self?.emitStatusChanged()
            }
        }
    }
}
