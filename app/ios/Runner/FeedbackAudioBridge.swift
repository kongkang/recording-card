import AVFoundation
import Flutter
import Foundation

/// 反馈长语音采集桥（`com.reai.recordingcard/feedback_audio`）。
///
/// 独立于硬件保底录音通道 `phone_mic`，直接将 16kHz / 16-bit / 单声道 LinearPCM
/// 流式写入本地 `.wav` 文件（最长 5 分钟），并定时回调实时音量电平与时长。
final class FeedbackAudioBridge: NSObject, AVAudioRecorderDelegate {
  static let shared = FeedbackAudioBridge()

  private var channel: FlutterMethodChannel?
  private var recorder: AVAudioRecorder?
  private var meterTimer: Timer?
  private var outputURL: URL?
  private var startedAt: Date?
  private let maxDurationSeconds: TimeInterval = 300.0

  func register(with messenger: FlutterBinaryMessenger) {
    let ch = FlutterMethodChannel(
      name: "com.reai.recordingcard/feedback_audio",
      binaryMessenger: messenger
    )
    ch.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result: result)
    }
    channel = ch
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "checkPermission":
      result(permissionText(AVAudioSession.sharedInstance().recordPermission))
    case "requestPermission":
      let session = AVAudioSession.sharedInstance()
      if session.recordPermission != .undetermined {
        result(permissionText(session.recordPermission))
        return
      }
      session.requestRecordPermission { [weak self] granted in
        DispatchQueue.main.async {
          result(granted ? "granted" : (self?.permissionText(session.recordPermission) ?? "denied"))
        }
      }
    case "start":
      let args = call.arguments as? [String: Any]
      let path = args?["path"] as? String
      startRecording(path: path, result: result)
    case "stop":
      stopRecording(result: result)
    case "cancel":
      cancelRecording()
      result(true)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func permissionText(_ perm: AVAudioSession.RecordPermission) -> String {
    switch perm {
    case .granted: return "granted"
    case .undetermined: return "notDetermined"
    case .denied: return "denied"
    @unknown default: return "denied"
    }
  }

  private func startRecording(path: String?, result: @escaping FlutterResult) {
    let session = AVAudioSession.sharedInstance()
    if session.recordPermission != .granted {
      result(FlutterError(code: "feedback_audio_denied", message: "未授予麦克风权限", details: nil))
      return
    }
    stopInternal(deleteFile: true)

    let targetURL: URL
    if let path, !path.isEmpty {
      targetURL = URL(fileURLWithPath: path)
    } else {
      targetURL = FileManager.default.temporaryDirectory.appendingPathComponent(
        "fb_voice_\(Int(Date().timeIntervalSince1970 * 1000)).wav"
      )
    }
    let dir = targetURL.deletingLastPathComponent()
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try? FileManager.default.removeItem(at: targetURL)

    let settings: [String: Any] = [
      AVFormatIDKey: Int(kAudioFormatLinearPCM),
      AVSampleRateKey: 16000.0,
      AVNumberOfChannelsKey: 1,
      AVLinearPCMBitDepthKey: 16,
      AVLinearPCMIsBigEndianKey: false,
      AVLinearPCMIsFloatKey: false,
    ]

    do {
      try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetooth])
      try session.setActive(true, options: [])
      let rec = try AVAudioRecorder(url: targetURL, settings: settings)
      rec.delegate = self
      rec.isMeteringEnabled = true
      guard rec.prepareToRecord(), rec.record() else {
        result(FlutterError(code: "feedback_audio_start_failed", message: "无法启动麦克风录音", details: nil))
        return
      }
      recorder = rec
      outputURL = targetURL
      startedAt = Date()
      startMeterTimer()
      result(targetURL.path)
    } catch {
      stopInternal(deleteFile: true)
      result(FlutterError(code: "feedback_audio_start_failed", message: error.localizedDescription, details: nil))
    }
  }

  private func startMeterTimer() {
    meterTimer?.invalidate()
    meterTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
      guard let self, let rec = self.recorder, rec.isRecording else { return }
      rec.updateMeters()
      let db = rec.averagePower(forChannel: 0)
      let norm = max(0.0, min(1.0, (Double(db) + 55.0) / 55.0))
      let durMs = Int((Date().timeIntervalSince(self.startedAt ?? Date())) * 1000.0)
      self.channel?.invokeMethod("onLevel", arguments: ["level": norm, "durationMs": durMs])
      if Double(durMs) / 1000.0 >= self.maxDurationSeconds {
        self.channel?.invokeMethod("onMaxDuration", arguments: ["durationMs": durMs])
      }
    }
  }

  private func stopRecording(result: @escaping FlutterResult) {
    let url = outputURL
    let durMs = startedAt.map { Int(Date().timeIntervalSince($0) * 1000.0) } ?? 0
    stopInternal(deleteFile: false)
    guard let url, FileManager.default.fileExists(atPath: url.path) else {
      result(nil)
      return
    }
    let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
    let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
    result(["path": url.path, "durationMs": durMs, "bytes": size])
  }

  private func cancelRecording() {
    stopInternal(deleteFile: true)
  }

  private func stopInternal(deleteFile: Bool) {
    meterTimer?.invalidate()
    meterTimer = nil
    if let rec = recorder {
      if rec.isRecording { rec.stop() }
      recorder = nil
    }
    if deleteFile, let url = outputURL {
      try? FileManager.default.removeItem(at: url)
    }
    if deleteFile {
      outputURL = nil
    }
    startedAt = nil
  }
}
