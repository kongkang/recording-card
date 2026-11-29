import CoreHaptics
import QuartzCore
import UIKit

enum WeakKeyHapticProfile {
  static let intensity: Float = 0.42
  static let sharpness: Float = 0.38
}

/// 键盘扩展使用可控强度的短瞬态触感（1:1 复刻 `reai_mobile_app`）。
/// Core Haptics 不可用时回退到 soft impact。
final class WeakKeyHapticFeedback {
  private let supportsHaptics = CHHapticEngine.capabilitiesForHardware().supportsHaptics
  private let fallback = UIImpactFeedbackGenerator(style: .soft)
  private var engine: CHHapticEngine?
  private var player: CHHapticPatternPlayer?

  func prepare() {
    fallback.prepare()
    guard supportsHaptics else { return }
    if engine == nil || player == nil {
      _ = configureEngine()
    }
    try? engine?.start()
  }

  func play() {
    if supportsHaptics {
      if playCoreHaptic() { return }
      engine = nil
      player = nil
      if configureEngine(), playCoreHaptic() { return }
    }
    fallback.impactOccurred(intensity: CGFloat(WeakKeyHapticProfile.intensity))
    fallback.prepare()
  }

  func stop() {
    engine?.stop(completionHandler: nil)
    player = nil
    engine = nil
  }

  private func configureEngine() -> Bool {
    do {
      let engine = try CHHapticEngine()
      engine.playsHapticsOnly = true
      engine.isAutoShutdownEnabled = true
      let event = CHHapticEvent(
        eventType: .hapticTransient,
        parameters: [
          CHHapticEventParameter(
            parameterID: .hapticIntensity,
            value: WeakKeyHapticProfile.intensity
          ),
          CHHapticEventParameter(
            parameterID: .hapticSharpness,
            value: WeakKeyHapticProfile.sharpness
          ),
        ],
        relativeTime: 0
      )
      let pattern = try CHHapticPattern(events: [event], parameters: [])
      self.engine = engine
      player = try engine.makePlayer(with: pattern)
      return true
    } catch {
      self.engine = nil
      player = nil
      return false
    }
  }

  private func playCoreHaptic() -> Bool {
    guard let engine, let player else { return false }
    do {
      try engine.start()
      try player.start(atTime: CHHapticTimeImmediate)
      return true
    } catch {
      return false
    }
  }
}

/// 录音中 7 柱丝滑波形（1:1 复刻 `reai_mobile_app` 的 `ReAIRecordingWaveformView`：`CADisplayLink` 60fps + 自适应包络）。
final class ReAIRecordingWaveformView: UIView {
  private let waveformLayer = CAShapeLayer()
  private var displayLink: CADisplayLink?
  private var phase: CGFloat = 0
  private var targetAudioLevel: CGFloat = 0
  private var smoothedAudioLevel: CGFloat = 0
  private var sessionPeakLevel: CGFloat = 0.04
  private var ambientLevel: CGFloat = 0.006
  private var displayedBarHeights = Array(repeating: CGFloat(8), count: 7)

  var audioLevel: CGFloat = 0 {
    didSet {
      targetAudioLevel = min(max(audioLevel, 0), 1)
    }
  }

  override init(frame: CGRect) {
    super.init(frame: frame)
    configure()
  }

  required init?(coder: NSCoder) {
    super.init(coder: coder)
    configure()
  }

  deinit {
    stopAnimating()
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    updateWaveformPath()
  }

  func startAnimating() {
    guard displayLink == nil else { return }
    let initialTargetLevel = targetAudioLevel
    resetSessionEnvelope()
    targetAudioLevel = initialTargetLevel
    let link = CADisplayLink(target: self, selector: #selector(handleFrame(_:)))
    link.add(to: .main, forMode: .common)
    displayLink = link
  }

  func stopAnimating() {
    displayLink?.invalidate()
    displayLink = nil
  }

  private func configure() {
    isOpaque = false
    alpha = 0
    waveformLayer.fillColor = UIColor.white.cgColor
    layer.addSublayer(waveformLayer)
  }

  @objc private func handleFrame(_ link: CADisplayLink) {
    let response: CGFloat = targetAudioLevel > smoothedAudioLevel ? 0.34 : 0.18
    smoothedAudioLevel += (targetAudioLevel - smoothedAudioLevel) * response
    if smoothedAudioLevel < 0.004 {
      smoothedAudioLevel = 0
    }
    updateAdaptiveEnvelope(level: smoothedAudioLevel)
    if smoothedAudioLevel > ambientLevel + 0.002 {
      phase += 0.075 + normalizedSessionLevel(smoothedAudioLevel) * 0.18
    }
    updateWaveformPath()
  }

  private func resetSessionEnvelope() {
    phase = 0
    targetAudioLevel = 0
    smoothedAudioLevel = 0
    sessionPeakLevel = 0.04
    ambientLevel = 0.006
    displayedBarHeights = Array(repeating: CGFloat(8), count: 7)
    updateWaveformPath()
  }

  private func updateAdaptiveEnvelope(level: CGFloat) {
    if level > sessionPeakLevel {
      sessionPeakLevel += (level - sessionPeakLevel) * 0.42
    } else {
      sessionPeakLevel = max(0.04, sessionPeakLevel * 0.995)
    }

    if level < max(0.035, sessionPeakLevel * 0.38) {
      ambientLevel += (level - ambientLevel) * 0.06
    }
    ambientLevel = min(max(ambientLevel, 0.004), sessionPeakLevel * 0.45)
  }

  private func normalizedSessionLevel(_ level: CGFloat) -> CGFloat {
    let usableRange = max(0.018, sessionPeakLevel - ambientLevel)
    let relativeLevel = min(max((level - ambientLevel) / usableRange, 0), 1)
    return pow(relativeLevel, 0.46)
  }

  private func updateWaveformPath() {
    guard bounds.width > 4, bounds.height > 4 else { return }

    let barCount = 7
    let spacing: CGFloat = 5
    let rect = bounds.insetBy(dx: 1, dy: 4)
    let barWidth: CGFloat = 5.6
    let totalWidth = CGFloat(barCount) * barWidth + CGFloat(barCount - 1) * spacing
    let startX = rect.midX - totalWidth / 2
    let centerY = rect.midY
    let maxHeight = min(rect.height, 58)
    let minHeight: CGFloat = 8
    let sessionLevel = normalizedSessionLevel(smoothedAudioLevel)
    let baseEnergy = sessionLevel > 0.02 ? sessionLevel : 0
    let envelope: [CGFloat] = [0.38, 0.62, 0.86, 1.0, 0.86, 0.62, 0.38]
    let path = UIBezierPath()

    for index in 0..<barCount {
      let indexOffset = CGFloat(index) - CGFloat(barCount - 1) / 2
      let localPulse = 0.82 + 0.18 * sin(phase + CGFloat(index) * 1.37)
      let centerLift = max(0, 1 - abs(indexOffset) / 4.2)
      let energy = min(1, baseEnergy * (0.74 + centerLift * 0.36) * localPulse)
      let targetHeight = minHeight + (maxHeight - minHeight) * envelope[index] * energy
      let response: CGFloat = targetHeight > displayedBarHeights[index] ? 0.42 : 0.24
      displayedBarHeights[index] += (targetHeight - displayedBarHeights[index]) * response
      let stabilizedHeight = max(minHeight, displayedBarHeights[index])
      let x = startX + CGFloat(index) * (barWidth + spacing)
      let barRect = CGRect(
        x: x,
        y: centerY - stabilizedHeight / 2,
        width: barWidth,
        height: stabilizedHeight
      )
      path.append(
        UIBezierPath(
          roundedRect: barRect,
          cornerRadius: barWidth / 2
        )
      )
    }

    waveformLayer.frame = bounds
    waveformLayer.path = path.cgPath
  }
}

/// 左上角品牌标识矢量绘制（1:1 复刻 `reai_mobile_app` 的 `ReAIKeyboardLogoMarkView`）。
final class ReAIKeyboardLogoMarkView: UIView {
  var primaryColor: UIColor = .label {
    didSet { setNeedsDisplay() }
  }

  var accentColor: UIColor = UIColor(red: 0.345, green: 0.753, blue: 0.286, alpha: 1) {
    didSet { setNeedsDisplay() }
  }

  override init(frame: CGRect) {
    super.init(frame: frame)
    isOpaque = false
    contentMode = .redraw
  }

  required init?(coder: NSCoder) {
    super.init(coder: coder)
    isOpaque = false
    contentMode = .redraw
  }

  override func draw(_ rect: CGRect) {
    guard let context = UIGraphicsGetCurrentContext(), bounds.width > 0, bounds.height > 0 else {
      return
    }

    context.saveGState()
    let side = min(bounds.width, bounds.height)
    let xOffset = bounds.midX - side / 2
    let yOffset = bounds.midY - side / 2
    context.translateBy(x: xOffset - 270 * side / 260, y: yOffset - 270 * side / 260)
    context.scaleBy(x: side / 260, y: side / 260)

    func fill(_ path: UIBezierPath, color: UIColor) {
      color.setFill()
      path.fill()
    }

    let leftCheek = UIBezierPath()
    leftCheek.move(to: CGPoint(x: 312.05, y: 480.22))
    leftCheek.addCurve(
      to: CGPoint(x: 274.47, y: 427.05),
      controlPoint1: CGPoint(x: 289.57, y: 472.26),
      controlPoint2: CGPoint(x: 274.47, y: 450.9)
    )
    leftCheek.addLine(to: CGPoint(x: 274.47, y: 372.07))
    leftCheek.addCurve(
      to: CGPoint(x: 312.05, y: 318.9),
      controlPoint1: CGPoint(x: 274.47, y: 348.23),
      controlPoint2: CGPoint(x: 289.57, y: 326.86)
    )
    leftCheek.addLine(to: CGPoint(x: 321.39, y: 345.29))
    leftCheek.addCurve(
      to: CGPoint(x: 302.47, y: 372.06),
      controlPoint1: CGPoint(x: 310.07, y: 349.3),
      controlPoint2: CGPoint(x: 302.47, y: 360.06)
    )
    leftCheek.addLine(to: CGPoint(x: 302.47, y: 427.04))
    leftCheek.addCurve(
      to: CGPoint(x: 321.39, y: 453.81),
      controlPoint1: CGPoint(x: 302.47, y: 439.04),
      controlPoint2: CGPoint(x: 310.07, y: 449.8)
    )
    leftCheek.close()
    fill(leftCheek, color: primaryColor)

    let rightCheek = UIBezierPath()
    rightCheek.move(to: CGPoint(x: 488.69, y: 480.22))
    rightCheek.addLine(to: CGPoint(x: 479.35, y: 453.83))
    rightCheek.addCurve(
      to: CGPoint(x: 498.27, y: 427.06),
      controlPoint1: CGPoint(x: 490.67, y: 449.82),
      controlPoint2: CGPoint(x: 498.27, y: 439.06)
    )
    rightCheek.addLine(to: CGPoint(x: 498.27, y: 372.08))
    rightCheek.addCurve(
      to: CGPoint(x: 479.35, y: 345.31),
      controlPoint1: CGPoint(x: 498.27, y: 360.08),
      controlPoint2: CGPoint(x: 490.67, y: 349.32)
    )
    rightCheek.addLine(to: CGPoint(x: 488.69, y: 318.92))
    rightCheek.addCurve(
      to: CGPoint(x: 526.27, y: 372.09),
      controlPoint1: CGPoint(x: 511.17, y: 326.88),
      controlPoint2: CGPoint(x: 526.27, y: 348.24)
    )
    rightCheek.addLine(to: CGPoint(x: 526.27, y: 427.07))
    rightCheek.addCurve(
      to: CGPoint(x: 488.69, y: 480.22),
      controlPoint1: CGPoint(x: 526.27, y: 450.91),
      controlPoint2: CGPoint(x: 511.17, y: 472.27)
    )
    rightCheek.close()
    fill(rightCheek, color: primaryColor)

    let nose = UIBezierPath()
    nose.move(to: CGPoint(x: 389.72, y: 472.34))
    nose.addLine(to: CGPoint(x: 359.46, y: 472.34))
    nose.addLine(to: CGPoint(x: 391.89, y: 328.09))
    nose.addLine(to: CGPoint(x: 422.15, y: 328.09))
    nose.close()
    fill(nose, color: accentColor)

    let question = UIBezierPath()
    question.move(to: CGPoint(x: 452.12, y: 427.37))
    question.addLine(to: CGPoint(x: 426.62, y: 415.81))
    question.addLine(to: CGPoint(x: 445.68, y: 373.75))
    question.addCurve(
      to: CGPoint(x: 445.55, y: 362.13),
      controlPoint1: CGPoint(x: 447.98, y: 368.67),
      controlPoint2: CGPoint(x: 446.59, y: 364.29)
    )
    question.addCurve(
      to: CGPoint(x: 436.56, y: 354.75),
      controlPoint1: CGPoint(x: 444.51, y: 359.97),
      controlPoint2: CGPoint(x: 441.97, y: 356.14)
    )
    question.addLine(to: CGPoint(x: 427.29, y: 352.38))
    question.addLine(to: CGPoint(x: 434.24, y: 325.26))
    question.addLine(to: CGPoint(x: 443.51, y: 327.63))
    question.addCurve(
      to: CGPoint(x: 470.79, y: 350.02),
      controlPoint1: CGPoint(x: 455.5, y: 330.7),
      controlPoint2: CGPoint(x: 465.44, y: 338.86)
    )
    question.addCurve(
      to: CGPoint(x: 471.17, y: 385.31),
      controlPoint1: CGPoint(x: 476.14, y: 361.18),
      controlPoint2: CGPoint(x: 476.28, y: 374.04)
    )
    question.close()
    fill(question, color: primaryColor)

    fill(UIBezierPath(ovalIn: CGRect(x: 326.23, y: 427.57, width: 32.04, height: 32.04)), color: accentColor)
    fill(UIBezierPath(ovalIn: CGRect(x: 414.76, y: 427.57, width: 32.04, height: 32.04)), color: primaryColor)

    context.restoreGState()
  }
}
