import CoreMotion
import Flutter
import Foundation
import UIKit

/// 摇一摇快速反馈检测桥（`com.reai.recordingcard/shake`）。
///
/// 仅在前台运行时以 25Hz 采样加速度计；「使劲摇一摇」判定为 600ms 窗口内
/// 至少出现两次合成加速度 > 2.65g 的峰值，触发后冷却 2.5s 防误触连发。
final class ShakeDetectorBridge {
  static let shared = ShakeDetectorBridge()

  private let motionManager = CMMotionManager()
  private let queue = OperationQueue()
  private var channel: FlutterMethodChannel?
  private var enabled = false
  private var peakTimes: [TimeInterval] = []
  private var lastPeakAt: TimeInterval = 0
  private var lastShakeAt: TimeInterval = 0
  private var bgObserver: NSObjectProtocol?
  private var fgObserver: NSObjectProtocol?

  private init() {
    queue.name = "com.reai.recordingcard.shake"
    queue.maxConcurrentOperationCount = 1
    let center = NotificationCenter.default
    bgObserver = center.addObserver(
      forName: UIApplication.didEnterBackgroundNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      self?.stopUpdates()
    }
    fgObserver = center.addObserver(
      forName: UIApplication.willEnterForegroundNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      guard let self, self.enabled else { return }
      self.startUpdates()
    }
  }

  func register(with messenger: FlutterBinaryMessenger) {
    let ch = FlutterMethodChannel(
      name: "com.reai.recordingcard/shake",
      binaryMessenger: messenger
    )
    ch.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result: result)
    }
    channel = ch
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "start":
      enabled = true
      startUpdates()
      result(motionManager.isAccelerometerAvailable)
    case "stop":
      enabled = false
      stopUpdates()
      result(true)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func startUpdates() {
    guard motionManager.isAccelerometerAvailable else { return }
    if motionManager.isAccelerometerActive { return }
    peakTimes.removeAll()
    motionManager.accelerometerUpdateInterval = 1.0 / 25.0
    motionManager.startAccelerometerUpdates(to: queue) { [weak self] data, _ in
      guard let self, let acc = data?.acceleration else { return }
      let gForce = sqrt(acc.x * acc.x + acc.y * acc.y + acc.z * acc.z)
      if gForce <= 2.65 { return }
      let now = ProcessInfo.processInfo.systemUptime
      if now - self.lastPeakAt < 0.14 { return }
      self.lastPeakAt = now
      self.peakTimes = self.peakTimes.filter { now - $0 <= 0.60 }
      self.peakTimes.append(now)
      if self.peakTimes.count >= 2 && (now - self.lastShakeAt) >= 2.5 {
        self.lastShakeAt = now
        self.peakTimes.removeAll()
        DispatchQueue.main.async { [weak self] in
          self?.channel?.invokeMethod("onShake", arguments: nil)
        }
      }
    }
  }

  private func stopUpdates() {
    if motionManager.isAccelerometerActive {
      motionManager.stopAccelerometerUpdates()
    }
    peakTimes.removeAll()
  }
}
