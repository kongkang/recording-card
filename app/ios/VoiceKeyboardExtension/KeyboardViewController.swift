import Darwin
import Foundation
import QuartzCore
import SwiftUI
import UIKit

/// 录音卡语音输入法键盘扩展 —— 1:1 复刻 `reai_mobile_app` (`ReAIKeyboard`) 已验证的视觉设计、核心几何动画与状态机：
/// - 透明融入 iOS 系统键盘材质（272pt），零模型、零麦克风采集；
/// - 静息 `154×58` 胶囊 <-> 录音 `116×116` 圆形 + 7 柱 60fps 声波与绿色脉冲晕环 <-> `166×54` 识别中渐变胶囊；
/// - 底部居中性「换行/发送」大胶囊，左右悬浮圆形工具键（撤回/重做、删除连删、@）；
/// - 150ms 轮询 + Darwin 通知双驱动，UUID 会话防丢命令，4.5s 启动超时 + 15s 转写超时防卡死。
final class KeyboardViewController: UIInputViewController {
  private enum Constants {
    static let appGroupId = "group.com.reai.recordingcard"
    static let darwinCmdNotification = "com.reai.recordingcard.kbd.cmd"
    static let darwinWaveNotification = "com.reai.recordingcard.kbd.wave"
    static let darwinResultNotification = "com.reai.recordingcard.kbd.result"
    static let darwinStateNotification = "com.reai.recordingcard.kbd.state"
    static let consumedTokensFileName = "voice_keyboard_consumed_ids.json"
    static let armDeepLinkURL = URL(string: "reai-mobile://keyboard/arm")!

    /// 状态心跳新鲜度窗口（宿主每 2s 写一次，留 4x 余量）
    static let hostFreshWindowMs: Int64 = 8_000
    /// `start` 发出后等待宿主进入 `recording` 的超时时间
    static let requestStartTimeoutSec: TimeInterval = 4.5
    /// `stop` 发出后等待 ASR 返回结果的超时时间，彻底避免卡在「识别中」
    static let transcribingTimeoutSec: TimeInterval = 15.0
    static let pollIntervalSec: TimeInterval = 0.15

    /// 1:1 复刻 `reai_mobile_app` VoiceSurface 核心尺寸
    static let keyboardHeight: CGFloat = 272
    static let voiceButtonCenterY: CGFloat = 144
    static let voiceButtonSize: CGFloat = 116
    static let voiceIdlePillWidth: CGFloat = 154
    static let voiceIdlePillHeight: CGFloat = 58
    static let voiceIconPointSize: CGFloat = 32
    static let voiceIconSize: CGFloat = 38
    static let voiceWaveformWidth: CGFloat = 84
    static let voiceWaveformHeight: CGFloat = 74
    static let voiceCapsuleWidth: CGFloat = 166
    static let voiceCapsuleHeight: CGFloat = 54
    static let voiceStatusBottomY: CGFloat = 106
    static let voiceCancelCenterY: CGFloat = 96
    static let voiceRecordingHintTopY: CGFloat = 215
    static let toolbarButtonWidth: CGFloat = 44
    static let toolbarButtonHeight: CGFloat = 42
    static let cancelButtonWidth: CGFloat = 42
    static let leadingControlInset: CGFloat = 24
    static let trailingControlInset: CGFloat = 24
    static let textSegmentStackLimit = 30
    static let idleStatus = "点击说话"
  }

  private enum LocalPhase: Equatable {
    case idle
    case requesting
    case recording
    case transcribing
  }

  private struct LayerGeometrySnapshot {
    let bounds: CGRect
    let position: CGPoint
    let cornerRadius: CGFloat
  }

  private struct HostStateSnapshot {
    let ready: Bool
    let phase: String
    let audioSource: String
    let sourceLabel: String
    let canStartDirectly: Bool
    let supportsBleRealtime: Bool
    let deviceName: String
    let audioLevel: CGFloat
    let lastPcmAtMs: Int64
    let updatedAtMs: Int64

    var isFresh: Bool {
      let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
      return updatedAtMs > 0 && (nowMs - updatedAtMs) <= Constants.hostFreshWindowMs
    }
  }

  private struct KeyboardPalette {
    let darkMode: Bool
    private let traits: UITraitCollection

    init(darkMode: Bool) {
      self.darkMode = darkMode
      self.traits = UITraitCollection(
        userInterfaceStyle: darkMode ? .dark : .light
      )
    }

    var interfaceStyle: UIUserInterfaceStyle {
      darkMode ? .dark : .light
    }

    var primaryText: UIColor {
      resolved(.label).withAlphaComponent(0.94)
    }

    var secondaryText: UIColor {
      resolved(.secondaryLabel).withAlphaComponent(0.92)
    }

    var tertiaryText: UIColor {
      resolved(.tertiaryLabel).withAlphaComponent(0.90)
    }

    var modeBadgeFill: UIColor {
      resolved(.tertiarySystemFill).withAlphaComponent(darkMode ? 0.70 : 0.62)
    }

    var controlFill: UIColor {
      resolved(.secondarySystemFill).withAlphaComponent(darkMode ? 0.72 : 0.68)
    }

    var elevatedControlFill: UIColor {
      darkMode
        ? UIColor.white.withAlphaComponent(0.16)
        : UIColor.white.withAlphaComponent(0.78)
    }

    var inactiveButtonFill: UIColor {
      resolved(.tertiarySystemFill).withAlphaComponent(darkMode ? 0.62 : 0.58)
    }

    var thinkingButtonFill: UIColor {
      darkMode
        ? UIColor.black.withAlphaComponent(0.74)
        : UIColor.label.resolvedColor(with: traits).withAlphaComponent(0.86)
    }

    var recordingButtonFill: UIColor {
      darkMode
        ? UIColor.black.withAlphaComponent(0.82)
        : UIColor.label.resolvedColor(with: traits).withAlphaComponent(0.90)
    }

    var shadowColor: UIColor {
      darkMode
        ? UIColor.black.withAlphaComponent(0.42)
        : UIColor.black.withAlphaComponent(0.14)
    }

    private func resolved(_ color: UIColor) -> UIColor {
      color.resolvedColor(with: traits)
    }
  }

  // MARK: - Views
  private var heightConstraint: NSLayoutConstraint?
  private var voiceButtonWidthConstraint: NSLayoutConstraint?
  private var voiceButtonHeightConstraint: NSLayoutConstraint?
  private var thinkingProgressWidthConstraint: NSLayoutConstraint?

  private let brandRowView = UIStackView()
  private let brandGlyphView = ReAIKeyboardLogoMarkView()
  private let brandLabel = UILabel()
  private let brandLinkContainer = UIView()
  private var brandLinkHost: UIHostingController<ReAIKeyboardBrandLinkView>?

  private let sourceCapsuleView = UIView()
  private let sourceDotView = UIView()
  private let sourceLabel = UILabel()

  private let accessHintContainer = UIView()
  private var accessHintHost: UIHostingController<ReAIKeyboardAccessHintView>?
  private var accessHintRenderKey = ""

  private let voiceHaloView = UIView()
  private let voiceButton = UIButton(type: .system)
  private let voiceButtonIconView = UIImageView(image: UIImage(systemName: "mic.fill"))
  private let voiceButtonTitleLabel = UILabel()
  private let voiceWaveformView = ReAIRecordingWaveformView()
  private let recordingHintLabel = UILabel()
  private let thinkingProgressView = UIView()

  private let voiceLinkContainer = UIView()
  private var voiceLinkHost: UIHostingController<ReAIKeyboardVoiceLinkView>?
  private var voiceLinkRenderKey = ""

  private let statusLabel = UILabel()
  private let cancelButton = UIButton(type: .system)
  private let undoButton = UIButton(type: .system)
  private let redoButton = UIButton(type: .system)
  private let deleteButton = UIButton(type: .system)
  private let mentionButton = UIButton(type: .system)
  private let returnButton = UIButton(type: .system)

  // MARK: - Haptics & Timers
  private let keyHapticFeedback = WeakKeyHapticFeedback()
  private let finishNotifyFeedback = UINotificationFeedbackGenerator()
  private var pollTimer: Timer?
  private var startTimeoutTimer: Timer?
  private var transcribingTimeoutTimer: Timer?
  private var thinkingProgressTimer: Timer?
  private var deleteRepeatTimer: Timer?
  private var deleteRepeatTickCount = 0

  // MARK: - State
  private var hasCompletedInitialAppearance = false
  private var hasKeyboardAccess = false
  private var localPhase: LocalPhase = .idle
  private var activeToken = ""
  private var hostState: HostStateSnapshot?
  private var hostRequiresArm = false
  private var currentAudioLevel: CGFloat = 0
  private var lastHandledResultUpdatedAtMs: Int64 = 0
  private var statusOverrideText: String?
  private var thinkingProgressAnimating = false
  private var thinkingStartedAtMs: Int64?
  private var thinkingProgressTargetWidth: CGFloat = 0
  private var consumedTokens: Set<String> = []
  private var consumedOrder: [String] = []
  private var undoTextSegments: [String] = []
  private var redoTextSegments: [String] = []
  private var lastObservedDocumentBefore = ""
  private var expectedDocumentBeforeAfterUndoRedo: String?

  private var isDarkKeyboard: Bool {
    textDocumentProxy.keyboardAppearance == .dark ||
      traitCollection.userInterfaceStyle == .dark
  }

  // MARK: - Lifecycle

  override func viewDidLoad() {
    super.viewDidLoad()
    hasDictationKey = true
    preferredContentSize = CGSize(width: 0, height: Constants.keyboardHeight)
    view.isOpaque = false
    inputView?.isOpaque = false
    configureLayout()
    registerDarwinObservers()
    refreshKeyboardAccess()
    refreshConsumedTokens()
    updateAppearance()
  }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    hasCompletedInitialAppearance = false
    preferredContentSize = CGSize(width: 0, height: Constants.keyboardHeight)
    refreshKeyboardAccess()
    refreshConsumedTokens()
    keyHapticFeedback.prepare()
    finishNotifyFeedback.prepare()
    startPolling()
    updateAppearance()
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    hasCompletedInitialAppearance = true
    updateAppearance()
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    hasCompletedInitialAppearance = false
    stopPolling()
    stopStartTimeout()
    stopTranscribingTimeout()
    stopDeleteRepeat()
    stopThinkingProgressAnimation()
    voiceWaveformView.stopAnimating()
    keyHapticFeedback.stop()
  }

  deinit {
    stopPolling()
    stopStartTimeout()
    stopTranscribingTimeout()
    stopDeleteRepeat()
    stopThinkingProgressAnimation()
    CFNotificationCenterRemoveEveryObserver(
      CFNotificationCenterGetDarwinNotifyCenter(),
      Unmanaged.passUnretained(self).toOpaque()
    )
  }

  override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
    super.traitCollectionDidChange(previousTraitCollection)
    updateAppearance()
  }

  override func textDidChange(_ textInput: UITextInput?) {
    super.textDidChange(textInput)
    updateAppearance()
  }

  // MARK: - Layout Configuration (1:1 reai_mobile_app Voice Surface)

  private func configureLayout() {
    heightConstraint = view.heightAnchor.constraint(equalToConstant: Constants.keyboardHeight)
    heightConstraint?.priority = UILayoutPriority(999)
    heightConstraint?.isActive = true

    brandRowView.translatesAutoresizingMaskIntoConstraints = false
    brandRowView.axis = .horizontal
    brandRowView.alignment = .center
    brandRowView.spacing = 8
    brandGlyphView.translatesAutoresizingMaskIntoConstraints = false
    brandGlyphView.backgroundColor = .clear
    brandLabel.text = "录音卡"
    brandLabel.font = roundedFont(size: 19, weight: .bold)
    brandLabel.baselineAdjustment = .alignCenters
    brandRowView.addArrangedSubview(brandGlyphView)
    brandRowView.addArrangedSubview(brandLabel)
    view.addSubview(brandRowView)

    brandLinkContainer.translatesAutoresizingMaskIntoConstraints = false
    brandLinkContainer.backgroundColor = .clear
    view.addSubview(brandLinkContainer)
    embedBrandLink()

    sourceCapsuleView.translatesAutoresizingMaskIntoConstraints = false
    sourceCapsuleView.layer.cornerRadius = 14
    sourceCapsuleView.layer.cornerCurve = .continuous
    sourceCapsuleView.isUserInteractionEnabled = true
    let releaseMicTap = UITapGestureRecognizer(target: self, action: #selector(handleSourceCapsuleTap))
    sourceCapsuleView.addGestureRecognizer(releaseMicTap)
    sourceDotView.translatesAutoresizingMaskIntoConstraints = false
    sourceDotView.layer.cornerRadius = 3.5
    sourceLabel.translatesAutoresizingMaskIntoConstraints = false
    sourceLabel.font = roundedFont(size: 12, weight: .semibold)
    sourceCapsuleView.addSubview(sourceDotView)
    sourceCapsuleView.addSubview(sourceLabel)
    view.addSubview(sourceCapsuleView)

    accessHintContainer.translatesAutoresizingMaskIntoConstraints = false
    accessHintContainer.isHidden = true
    view.addSubview(accessHintContainer)

    voiceHaloView.translatesAutoresizingMaskIntoConstraints = false
    voiceHaloView.isUserInteractionEnabled = false
    voiceHaloView.alpha = 0
    voiceHaloView.layer.cornerRadius = (Constants.voiceButtonSize + 44) / 2
    view.addSubview(voiceHaloView)

    voiceButton.translatesAutoresizingMaskIntoConstraints = false
    voiceButton.tintColor = .white
    voiceButton.layer.cornerRadius = Constants.voiceButtonSize / 2
    voiceButton.layer.cornerCurve = .continuous
    voiceButton.clipsToBounds = true
    voiceButton.setImage(nil, for: .normal)
    voiceButton.setTitle(nil, for: .normal)
    voiceButton.accessibilityLabel = "语音输入"
    voiceButton.addTarget(self, action: #selector(handleButtonTouchDown), for: .touchDown)
    voiceButton.addTarget(self, action: #selector(handleVoiceTap), for: .touchUpInside)
    view.addSubview(voiceButton)

    voiceButtonIconView.translatesAutoresizingMaskIntoConstraints = false
    voiceButtonIconView.contentMode = .scaleAspectFit
    voiceButtonIconView.isUserInteractionEnabled = false
    voiceButtonIconView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(
      pointSize: Constants.voiceIconPointSize,
      weight: .semibold
    )
    view.addSubview(voiceButtonIconView)

    voiceButtonTitleLabel.translatesAutoresizingMaskIntoConstraints = false
    voiceButtonTitleLabel.textAlignment = .center
    voiceButtonTitleLabel.font = roundedFont(size: 18, weight: .bold)
    voiceButtonTitleLabel.adjustsFontSizeToFitWidth = true
    voiceButtonTitleLabel.minimumScaleFactor = 0.72
    voiceButtonTitleLabel.isUserInteractionEnabled = false
    voiceButtonTitleLabel.alpha = 0
    view.addSubview(voiceButtonTitleLabel)

    voiceWaveformView.translatesAutoresizingMaskIntoConstraints = false
    voiceWaveformView.isUserInteractionEnabled = false
    voiceWaveformView.isHidden = true
    view.addSubview(voiceWaveformView)

    recordingHintLabel.translatesAutoresizingMaskIntoConstraints = false
    recordingHintLabel.text = "再次点击以完成"
    recordingHintLabel.textAlignment = .center
    recordingHintLabel.font = roundedFont(size: 16, weight: .semibold)
    recordingHintLabel.isHidden = true
    view.addSubview(recordingHintLabel)

    thinkingProgressView.translatesAutoresizingMaskIntoConstraints = false
    thinkingProgressView.isUserInteractionEnabled = false
    thinkingProgressView.isHidden = true
    thinkingProgressView.layer.masksToBounds = true
    thinkingProgressView.layer.cornerCurve = .continuous
    voiceButton.insertSubview(thinkingProgressView, at: 0)

    voiceLinkContainer.translatesAutoresizingMaskIntoConstraints = false
    voiceLinkContainer.isHidden = true
    view.addSubview(voiceLinkContainer)

    cancelButton.translatesAutoresizingMaskIntoConstraints = false
    cancelButton.setImage(UIImage(systemName: "xmark"), for: .normal)
    cancelButton.imageView?.preferredSymbolConfiguration = UIImage.SymbolConfiguration(
      pointSize: 21,
      weight: .semibold
    )
    cancelButton.layer.cornerRadius = Constants.toolbarButtonHeight / 2
    cancelButton.clipsToBounds = true
    cancelButton.isHidden = true
    cancelButton.accessibilityLabel = "取消本次语音输入"
    cancelButton.addTarget(self, action: #selector(handleButtonTouchDown), for: .touchDown)
    cancelButton.addTarget(self, action: #selector(handleCancelTap), for: .touchUpInside)
    view.addSubview(cancelButton)

    statusLabel.text = Constants.idleStatus
    statusLabel.textAlignment = .center
    statusLabel.font = roundedFont(size: 16, weight: .semibold)
    statusLabel.numberOfLines = 2
    statusLabel.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(statusLabel)

    configureToolButton(deleteButton, systemName: "delete.left", accessibilityLabel: "删除")
    deleteButton.addTarget(self, action: #selector(handleDeleteTouchDown), for: .touchDown)
    deleteButton.addTarget(self, action: #selector(handleDeleteTouchEnd), for: .touchUpInside)
    deleteButton.addTarget(self, action: #selector(handleDeleteTouchEnd), for: .touchUpOutside)
    deleteButton.addTarget(self, action: #selector(handleDeleteTouchEnd), for: .touchCancel)
    view.addSubview(deleteButton)

    returnButton.translatesAutoresizingMaskIntoConstraints = false
    returnButton.titleLabel?.font = roundedFont(size: 17, weight: .semibold)
    returnButton.contentEdgeInsets = UIEdgeInsets(top: 0, left: 22, bottom: 0, right: 22)
    returnButton.layer.cornerRadius = Constants.toolbarButtonHeight / 2
    returnButton.accessibilityLabel = "换行或发送"
    returnButton.addTarget(self, action: #selector(handleButtonTouchDown), for: .touchDown)
    returnButton.addTarget(self, action: #selector(handleReturnTap), for: .touchUpInside)
    view.addSubview(returnButton)

    configureToolButton(mentionButton, systemName: "at", accessibilityLabel: "插入 @")
    mentionButton.addTarget(self, action: #selector(handleButtonTouchDown), for: .touchDown)
    mentionButton.addTarget(self, action: #selector(handleMentionTap), for: .touchUpInside)
    view.addSubview(mentionButton)

    configureToolButton(undoButton, systemName: "arrow.uturn.backward", accessibilityLabel: "撤回")
    undoButton.addTarget(self, action: #selector(handleButtonTouchDown), for: .touchDown)
    undoButton.addTarget(self, action: #selector(handleUndoTap), for: .touchUpInside)
    view.addSubview(undoButton)

    configureToolButton(redoButton, systemName: "arrow.uturn.forward", accessibilityLabel: "重做")
    redoButton.addTarget(self, action: #selector(handleButtonTouchDown), for: .touchDown)
    redoButton.addTarget(self, action: #selector(handleRedoTap), for: .touchUpInside)
    view.addSubview(redoButton)

    voiceButtonWidthConstraint = voiceButton.widthAnchor.constraint(equalToConstant: Constants.voiceIdlePillWidth)
    voiceButtonHeightConstraint = voiceButton.heightAnchor.constraint(equalToConstant: Constants.voiceIdlePillHeight)
    voiceButtonWidthConstraint?.isActive = true
    voiceButtonHeightConstraint?.isActive = true
    thinkingProgressWidthConstraint = thinkingProgressView.widthAnchor.constraint(equalToConstant: 0)
    thinkingProgressWidthConstraint?.isActive = true

    NSLayoutConstraint.activate([
      brandRowView.topAnchor.constraint(equalTo: view.topAnchor, constant: 10),
      brandRowView.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: Constants.leadingControlInset),
      brandRowView.heightAnchor.constraint(equalToConstant: 30),

      brandGlyphView.widthAnchor.constraint(equalToConstant: 26),
      brandGlyphView.heightAnchor.constraint(equalToConstant: 26),

      brandLinkContainer.topAnchor.constraint(equalTo: brandRowView.topAnchor),
      brandLinkContainer.leadingAnchor.constraint(equalTo: brandRowView.leadingAnchor),
      brandLinkContainer.trailingAnchor.constraint(equalTo: brandRowView.trailingAnchor),
      brandLinkContainer.bottomAnchor.constraint(equalTo: brandRowView.bottomAnchor),

      sourceCapsuleView.centerYAnchor.constraint(equalTo: brandRowView.centerYAnchor),
      sourceCapsuleView.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -18),
      sourceCapsuleView.heightAnchor.constraint(equalToConstant: 28),
      sourceCapsuleView.leadingAnchor.constraint(greaterThanOrEqualTo: brandRowView.trailingAnchor, constant: 10),

      sourceDotView.leadingAnchor.constraint(equalTo: sourceCapsuleView.leadingAnchor, constant: 10),
      sourceDotView.centerYAnchor.constraint(equalTo: sourceCapsuleView.centerYAnchor),
      sourceDotView.widthAnchor.constraint(equalToConstant: 7),
      sourceDotView.heightAnchor.constraint(equalToConstant: 7),

      sourceLabel.leadingAnchor.constraint(equalTo: sourceDotView.trailingAnchor, constant: 6),
      sourceLabel.trailingAnchor.constraint(equalTo: sourceCapsuleView.trailingAnchor, constant: -10),
      sourceLabel.centerYAnchor.constraint(equalTo: sourceCapsuleView.centerYAnchor),

      accessHintContainer.centerYAnchor.constraint(equalTo: brandRowView.centerYAnchor),
      accessHintContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
      accessHintContainer.trailingAnchor.constraint(equalTo: sourceCapsuleView.leadingAnchor, constant: -6),
      accessHintContainer.heightAnchor.constraint(equalToConstant: 44),

      voiceHaloView.centerXAnchor.constraint(equalTo: voiceButton.centerXAnchor),
      voiceHaloView.centerYAnchor.constraint(equalTo: voiceButton.centerYAnchor),
      voiceHaloView.widthAnchor.constraint(equalToConstant: Constants.voiceButtonSize + 44),
      voiceHaloView.heightAnchor.constraint(equalToConstant: Constants.voiceButtonSize + 44),

      voiceButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
      voiceButton.centerYAnchor.constraint(equalTo: view.topAnchor, constant: Constants.voiceButtonCenterY),

      voiceButtonIconView.centerXAnchor.constraint(equalTo: voiceButton.centerXAnchor),
      voiceButtonIconView.centerYAnchor.constraint(equalTo: voiceButton.centerYAnchor),
      voiceButtonIconView.widthAnchor.constraint(equalToConstant: Constants.voiceIconSize),
      voiceButtonIconView.heightAnchor.constraint(equalToConstant: Constants.voiceIconSize),

      voiceButtonTitleLabel.centerXAnchor.constraint(equalTo: voiceButton.centerXAnchor),
      voiceButtonTitleLabel.centerYAnchor.constraint(equalTo: voiceButton.centerYAnchor),
      voiceButtonTitleLabel.widthAnchor.constraint(lessThanOrEqualToConstant: Constants.voiceCapsuleWidth - 28),
      voiceButtonTitleLabel.heightAnchor.constraint(equalToConstant: 24),

      voiceWaveformView.centerXAnchor.constraint(equalTo: voiceButton.centerXAnchor),
      voiceWaveformView.centerYAnchor.constraint(equalTo: voiceButton.centerYAnchor),
      voiceWaveformView.widthAnchor.constraint(equalToConstant: Constants.voiceWaveformWidth),
      voiceWaveformView.heightAnchor.constraint(equalToConstant: Constants.voiceWaveformHeight),

      recordingHintLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
      recordingHintLabel.topAnchor.constraint(equalTo: view.topAnchor, constant: Constants.voiceRecordingHintTopY),
      recordingHintLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 220),
      recordingHintLabel.heightAnchor.constraint(equalToConstant: 22),

      thinkingProgressView.leadingAnchor.constraint(equalTo: voiceButton.leadingAnchor),
      thinkingProgressView.topAnchor.constraint(equalTo: voiceButton.topAnchor),
      thinkingProgressView.bottomAnchor.constraint(equalTo: voiceButton.bottomAnchor),

      voiceLinkContainer.centerXAnchor.constraint(equalTo: voiceButton.centerXAnchor),
      voiceLinkContainer.centerYAnchor.constraint(equalTo: voiceButton.centerYAnchor),
      voiceLinkContainer.widthAnchor.constraint(equalToConstant: Constants.voiceIdlePillWidth),
      voiceLinkContainer.heightAnchor.constraint(equalToConstant: Constants.voiceIdlePillHeight),

      cancelButton.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -Constants.trailingControlInset),
      cancelButton.centerYAnchor.constraint(equalTo: view.topAnchor, constant: Constants.voiceCancelCenterY),
      cancelButton.widthAnchor.constraint(equalToConstant: Constants.cancelButtonWidth),
      cancelButton.heightAnchor.constraint(equalToConstant: Constants.toolbarButtonHeight),

      statusLabel.bottomAnchor.constraint(equalTo: view.topAnchor, constant: Constants.voiceStatusBottomY),
      statusLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
      statusLabel.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 48),
      statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: cancelButton.leadingAnchor, constant: -10),

      deleteButton.trailingAnchor.constraint(equalTo: mentionButton.trailingAnchor),
      deleteButton.bottomAnchor.constraint(equalTo: mentionButton.topAnchor, constant: -8),
      deleteButton.widthAnchor.constraint(equalToConstant: Constants.toolbarButtonWidth),
      deleteButton.heightAnchor.constraint(equalToConstant: Constants.toolbarButtonHeight),

      returnButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
      returnButton.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -16),
      returnButton.heightAnchor.constraint(equalToConstant: Constants.toolbarButtonHeight),
      returnButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 112),

      mentionButton.trailingAnchor.constraint(equalTo: cancelButton.trailingAnchor),
      mentionButton.centerYAnchor.constraint(equalTo: returnButton.centerYAnchor),
      mentionButton.widthAnchor.constraint(equalToConstant: Constants.toolbarButtonWidth),
      mentionButton.heightAnchor.constraint(equalToConstant: Constants.toolbarButtonHeight),

      undoButton.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: Constants.leadingControlInset),
      undoButton.centerYAnchor.constraint(equalTo: deleteButton.centerYAnchor),
      undoButton.widthAnchor.constraint(equalToConstant: Constants.toolbarButtonWidth),
      undoButton.heightAnchor.constraint(equalToConstant: Constants.toolbarButtonHeight),

      redoButton.leadingAnchor.constraint(equalTo: undoButton.leadingAnchor),
      redoButton.centerYAnchor.constraint(equalTo: mentionButton.centerYAnchor),
      redoButton.widthAnchor.constraint(equalToConstant: Constants.toolbarButtonWidth),
      redoButton.heightAnchor.constraint(equalToConstant: Constants.toolbarButtonHeight),
    ])
  }

  private func configureToolButton(
    _ button: UIButton,
    systemName: String,
    accessibilityLabel: String
  ) {
    button.translatesAutoresizingMaskIntoConstraints = false
    button.setImage(UIImage(systemName: systemName), for: .normal)
    button.imageView?.preferredSymbolConfiguration = UIImage.SymbolConfiguration(
      pointSize: 19,
      weight: .semibold
    )
    button.layer.cornerRadius = Constants.toolbarButtonHeight / 2
    button.accessibilityLabel = accessibilityLabel
  }

  private func roundedFont(size: CGFloat, weight: UIFont.Weight) -> UIFont {
    let font = UIFont.systemFont(ofSize: size, weight: weight)
    guard let descriptor = font.fontDescriptor.withDesign(.rounded) else { return font }
    return UIFont(descriptor: descriptor, size: size)
  }

  // MARK: - Appearance & Animations (1:1 reai_mobile_app)

  private func updateAppearance() {
    guard hasCompletedInitialAppearance else {
      UIView.performWithoutAnimation {
        updateAppearanceContent(allowsVisualAnimation: false)
      }
      return
    }
    updateAppearanceContent(allowsVisualAnimation: true)
  }

  private func updateAppearanceContent(allowsVisualAnimation: Bool) {
    let darkMode = isDarkKeyboard
    let palette = KeyboardPalette(darkMode: darkMode)

    syncTextSegmentStacks(hasInputText: hasHostInputText())
    let canUndoText = canUndoLatestTextSegment()
    let canRedoText = !redoTextSegments.isEmpty

    view.overrideUserInterfaceStyle = palette.interfaceStyle
    inputView?.overrideUserInterfaceStyle = palette.interfaceStyle
    // 不自铺实色背景，透出系统键盘自然毛玻璃底色（1:1 reai_mobile_app）
    view.backgroundColor = nil
    inputView?.backgroundColor = nil

    let primaryText = palette.primaryText
    let secondaryText = palette.secondaryText
    let brandGreen = UIColor(red: 0.169, green: 0.788, blue: 0.329, alpha: 1)

    brandLabel.textColor = primaryText
    brandGlyphView.primaryColor = primaryText
    brandGlyphView.accentColor = brandGreen

    // Top-right source capability pill
    sourceCapsuleView.backgroundColor = palette.modeBadgeFill
    if !hasKeyboardAccess {
      sourceDotView.backgroundColor = UIColor.systemOrange
      sourceLabel.text = "无完全访问"
    } else if let st = hostState, st.isFresh {
      sourceDotView.backgroundColor = st.canStartDirectly ? brandGreen : UIColor.systemOrange
      sourceLabel.text = shortSourceBadge(for: st)
    } else {
      sourceDotView.backgroundColor = UIColor.systemOrange
      sourceLabel.text = "待激活"
    }
    sourceLabel.textColor = secondaryText

    let readyToRecord = isReadyToStart()
    let showsCenterLink = hasKeyboardAccess && localPhase == .idle && !readyToRecord

    statusLabel.textColor = secondaryText
    recordingHintLabel.textColor = secondaryText.withAlphaComponent(0.92)
    voiceButtonIconView.tintColor = (readyToRecord || localPhase != .idle)
      ? .white
      : palette.tertiaryText
    voiceButtonTitleLabel.textColor = UIColor(white: 1, alpha: 0.78)

    let topStatusText: String
    if let overrideText = statusOverrideText, !overrideText.isEmpty {
      topStatusText = overrideText
    } else {
      switch localPhase {
      case .idle:
        if !hasKeyboardAccess {
          topStatusText = ""
        } else if readyToRecord {
          topStatusText = Constants.idleStatus
        } else {
          topStatusText = "点击开启语音输入"
        }
      case .requesting, .recording:
        topStatusText = ""
      case .transcribing:
        topStatusText = thinkingElapsedSeconds() >= 5 ? "音频较长，可能需要多等一会儿" : ""
      }
    }
    statusLabel.text = topStatusText
    applyAlpha(
      to: statusLabel,
      visible: !topStatusText.isEmpty,
      animated: allowsVisualAnimation,
      duration: topStatusText.isEmpty ? 0.08 : 0.16
    )

    renderAccessHint(darkMode: darkMode)
    renderVoiceLink(visible: showsCenterLink, darkMode: darkMode)

    let isThinking = localPhase == .transcribing
    let isRecording = localPhase == .recording
    let isRecordingShape = localPhase == .requesting || isRecording
    let buttonWidth: CGFloat
    let buttonHeight: CGFloat
    if isRecordingShape {
      buttonWidth = Constants.voiceButtonSize
      buttonHeight = Constants.voiceButtonSize
    } else if isThinking {
      buttonWidth = Constants.voiceCapsuleWidth
      buttonHeight = Constants.voiceCapsuleHeight
    } else {
      buttonWidth = Constants.voiceIdlePillWidth
      buttonHeight = Constants.voiceIdlePillHeight
    }

    if isThinking {
      voiceButtonTitleLabel.text = "识别中"
      voiceButton.backgroundColor = palette.thinkingButtonFill
      thinkingProgressView.isHidden = false
      thinkingProgressView.backgroundColor = UIColor.white.withAlphaComponent(0.13)
      voiceWaveformView.stopAnimating()
    } else if isRecordingShape {
      voiceButtonTitleLabel.text = nil
      voiceButton.backgroundColor = palette.recordingButtonFill
      thinkingProgressView.isHidden = true
      if isRecording {
        voiceWaveformView.audioLevel = currentAudioLevel
        voiceWaveformView.startAnimating()
      } else {
        voiceWaveformView.stopAnimating()
      }
    } else {
      voiceButtonTitleLabel.text = nil
      voiceButton.backgroundColor = readyToRecord
        ? palette.recordingButtonFill
        : palette.inactiveButtonFill
      thinkingProgressView.isHidden = true
      voiceWaveformView.stopAnimating()
    }

    voiceButton.alpha = hasKeyboardAccess ? 1 : 0.78
    voiceButton.isHidden = showsCenterLink
    voiceButtonIconView.isHidden = voiceButton.isHidden
    applyAlpha(
      to: voiceButtonIconView,
      visible: !voiceButtonIconView.isHidden && !isRecording && !isThinking,
      animated: allowsVisualAnimation,
      duration: (isRecording || isThinking) ? 0.08 : 0.12
    )
    voiceButtonTitleLabel.isHidden = voiceButton.isHidden
    applyAlpha(
      to: voiceButtonTitleLabel,
      visible: !voiceButtonTitleLabel.isHidden && isThinking,
      animated: allowsVisualAnimation,
      duration: 0.12
    )
    voiceWaveformView.isHidden = voiceButton.isHidden || !isRecording
    applyAlpha(
      to: voiceWaveformView,
      visible: !voiceWaveformView.isHidden && isRecording,
      animated: allowsVisualAnimation,
      duration: isRecording ? 0.12 : 0.08
    )
    recordingHintLabel.isHidden = false
    applyAlpha(
      to: recordingHintLabel,
      visible: isRecording,
      animated: allowsVisualAnimation,
      duration: isRecording ? 0.14 : 0.08
    )

    applyVoiceButtonGeometry(
      targetSize: CGSize(width: buttonWidth, height: buttonHeight),
      targetCornerRadius: buttonHeight / 2,
      animated: allowsVisualAnimation && !voiceButton.isHidden
    )

    voiceButton.layer.shadowColor = palette.shadowColor.cgColor
    voiceButton.layer.shadowOpacity = 1
    voiceButton.layer.shadowRadius = isRecordingShape ? 18 : 14
    voiceButton.layer.shadowOffset = CGSize(width: 0, height: isRecordingShape ? 10 : 6)

    let haloVisible = localPhase == .recording
    let haloScale = haloVisible ? recordingHaloScale(currentAudioLevel) : 0.62
    voiceHaloView.backgroundColor = brandGreen.withAlphaComponent(haloVisible ? 0.14 : 0)
    let applyHalo = {
      self.voiceHaloView.alpha = haloVisible ? 1 : 0
      self.voiceHaloView.transform = CGAffineTransform(scaleX: haloScale, y: haloScale)
    }
    if allowsVisualAnimation {
      UIView.animate(
        withDuration: 0.22,
        delay: 0,
        options: [.allowUserInteraction, .beginFromCurrentState, .curveEaseOut],
        animations: applyHalo
      )
    } else {
      applyHalo()
    }

    if isThinking {
      startThinkingProgressAnimation(width: buttonWidth, animated: allowsVisualAnimation)
    } else {
      stopThinkingProgressAnimation()
    }

    let showsCancel = hasKeyboardAccess && (localPhase == .recording || localPhase == .requesting)
    cancelButton.isHidden = !showsCancel
    let toolBackground = palette.elevatedControlFill
    let toolForeground = primaryText.withAlphaComponent(0.82)
    cancelButton.backgroundColor = toolBackground
    cancelButton.tintColor = toolForeground

    let hidesTools = localPhase != .idle
    deleteButton.isHidden = hidesTools
    returnButton.isHidden = hidesTools
    mentionButton.isHidden = hidesTools
    undoButton.isHidden = hidesTools || !canUndoText
    redoButton.isHidden = hidesTools || !canRedoText

    deleteButton.backgroundColor = toolBackground
    deleteButton.tintColor = toolForeground
    let returnEnabled = hasHostInputText() || textDocumentProxy.returnKeyType == .default
    returnButton.isEnabled = returnEnabled
    returnButton.alpha = returnEnabled ? 1 : 0.58
    returnButton.backgroundColor = returnEnabled ? toolBackground : palette.controlFill
    returnButton.setTitleColor(
      returnEnabled ? toolForeground : secondaryText.withAlphaComponent(0.55),
      for: .normal
    )
    returnButton.setTitle(returnKeyTitle(), for: .normal)

    mentionButton.backgroundColor = toolBackground
    mentionButton.tintColor = toolForeground
    undoButton.backgroundColor = toolBackground
    undoButton.tintColor = toolForeground
    redoButton.backgroundColor = toolBackground
    redoButton.tintColor = toolForeground
  }

  private func shortSourceBadge(for st: HostStateSnapshot) -> String {
    if st.audioSource == "watch_on_demand" {
      return "手表麦"
    }
    if st.audioSource == "ble_live" || st.audioSource == "ble_on_demand" {
      return st.deviceName.isEmpty ? "蓝牙麦" : st.deviceName
    }
    if st.audioSource == "phone_mic_live" {
      return st.canStartDirectly ? "手机麦 ×" : "待激活"
    }
    if st.audioSource == "phone_mic_on_demand" {
      return st.canStartDirectly ? "手机麦" : "待激活"
    }
    if st.audioSource == "slice_only_fallback" {
      return st.canStartDirectly ? "手机麦" : (st.sourceLabel.isEmpty ? "点击激活" : st.sourceLabel)
    }
    return st.canStartDirectly ? "已就绪" : "待激活"
  }

  private func isReadyToStart() -> Bool {
    guard hasKeyboardAccess, !hostRequiresArm, let st = hostState else {
      return false
    }
    return st.isFresh && st.canStartDirectly
  }

  @objc private func handleSourceCapsuleTap() {
    guard hasKeyboardAccess, localPhase == .idle, let st = hostState else { return }
    guard st.audioSource == "phone_mic_live", st.canStartDirectly else { return }
    keyHapticFeedback.play()
    finishNotifyFeedback.notificationOccurred(.success)
    let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
    let token = "rel-\(nowMs)-\(UUID().uuidString.prefix(6))"
    sendTimestampCommand(type: "release_mic", timestampMs: nowMs, token: token)
    statusOverrideText = "已关闭临时手机麦"
    updateAppearance()
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in
      guard let self, self.statusOverrideText == "已关闭临时手机麦" else { return }
      self.statusOverrideText = nil
      self.updateAppearance()
    }
  }

  // MARK: - SwiftUI Embedded Links (1:1 reai_mobile_app)

  private func embedBrandLink() {
    let host = UIHostingController(rootView: ReAIKeyboardBrandLinkView(url: Constants.armDeepLinkURL))
    host.view.translatesAutoresizingMaskIntoConstraints = false
    host.view.backgroundColor = .clear
    addChild(host)
    brandLinkContainer.addSubview(host.view)
    host.didMove(toParent: self)
    NSLayoutConstraint.activate([
      host.view.topAnchor.constraint(equalTo: brandLinkContainer.topAnchor),
      host.view.leadingAnchor.constraint(equalTo: brandLinkContainer.leadingAnchor),
      host.view.trailingAnchor.constraint(equalTo: brandLinkContainer.trailingAnchor),
      host.view.bottomAnchor.constraint(equalTo: brandLinkContainer.bottomAnchor),
    ])
    brandLinkHost = host
  }

  private func renderAccessHint(darkMode: Bool) {
    let shouldShow = !hasKeyboardAccess
    accessHintContainer.isHidden = !shouldShow
    brandRowView.isHidden = shouldShow
    brandLinkContainer.isHidden = shouldShow
    guard shouldShow else { return }

    let key = "\(darkMode)"
    guard key != accessHintRenderKey else { return }
    accessHintRenderKey = key

    accessHintHost?.willMove(toParent: nil)
    accessHintHost?.view.removeFromSuperview()
    accessHintHost?.removeFromParent()

    let root = ReAIKeyboardAccessHintView(
      url: Constants.armDeepLinkURL,
      settingsURL: URL(string: UIApplication.openSettingsURLString)
    )
    let host = UIHostingController(rootView: root)
    host.view.translatesAutoresizingMaskIntoConstraints = false
    host.view.backgroundColor = .clear
    addChild(host)
    accessHintContainer.addSubview(host.view)
    host.didMove(toParent: self)
    NSLayoutConstraint.activate([
      host.view.topAnchor.constraint(equalTo: accessHintContainer.topAnchor),
      host.view.leadingAnchor.constraint(equalTo: accessHintContainer.leadingAnchor),
      host.view.trailingAnchor.constraint(equalTo: accessHintContainer.trailingAnchor),
      host.view.bottomAnchor.constraint(equalTo: accessHintContainer.bottomAnchor),
    ])
    accessHintHost = host
  }

  private func renderVoiceLink(visible: Bool, darkMode: Bool) {
    voiceLinkContainer.isHidden = !visible
    guard visible else { return }

    let key = "\(darkMode)"
    guard key != voiceLinkRenderKey else { return }
    voiceLinkRenderKey = key

    voiceLinkHost?.willMove(toParent: nil)
    voiceLinkHost?.view.removeFromSuperview()
    voiceLinkHost?.removeFromParent()

    let root = ReAIKeyboardVoiceLinkView(
      darkMode: darkMode,
      onTouchDown: { [weak self] in
        self?.statusOverrideText = nil
        self?.hostRequiresArm = false
        self?.keyHapticFeedback.play()
      }
    )
    let host = UIHostingController(rootView: root)
    host.view.translatesAutoresizingMaskIntoConstraints = false
    host.view.backgroundColor = .clear
    addChild(host)
    voiceLinkContainer.addSubview(host.view)
    host.didMove(toParent: self)
    NSLayoutConstraint.activate([
      host.view.topAnchor.constraint(equalTo: voiceLinkContainer.topAnchor),
      host.view.leadingAnchor.constraint(equalTo: voiceLinkContainer.leadingAnchor),
      host.view.trailingAnchor.constraint(equalTo: voiceLinkContainer.trailingAnchor),
      host.view.bottomAnchor.constraint(equalTo: voiceLinkContainer.bottomAnchor),
    ])
    voiceLinkHost = host
  }

  // MARK: - Actions

  @objc private func handleButtonTouchDown() {
    keyHapticFeedback.play()
  }

  @objc private func handleVoiceTap() {
    guard hasKeyboardAccess else {
      finishNotifyFeedback.notificationOccurred(.warning)
      statusOverrideText = "请开启完全访问后使用"
      updateAppearance()
      return
    }
    switch localPhase {
    case .idle:
      startDictation()
    case .requesting, .recording:
      stopDictation()
    case .transcribing:
      break
    }
  }

  private func startDictation() {
    guard isReadyToStart() else {
      hostRequiresArm = true
      updateAppearance()
      return
    }
    statusOverrideText = nil
    activeToken = UUID().uuidString
    localPhase = .requesting
    currentAudioLevel = 0.08
    updateAppearance()
    startStartTimeout()
    let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
    sendTimestampCommand(type: "start", timestampMs: nowMs, token: activeToken)
  }

  private func stopDictation() {
    stopStartTimeout()
    localPhase = .transcribing
    currentAudioLevel = 0
    updateAppearance()
    startTranscribingTimeout()
    let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
    sendTimestampCommand(type: "stop", timestampMs: nowMs, token: activeToken)
  }

  @objc private func handleCancelTap() {
    guard localPhase == .recording || localPhase == .requesting || localPhase == .transcribing else {
      return
    }
    stopStartTimeout()
    stopTranscribingTimeout()
    let cancelled = activeToken
    activeToken = ""
    localPhase = .idle
    currentAudioLevel = 0
    statusOverrideText = nil
    updateAppearance()
    let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
    sendTimestampCommand(type: "cancel", timestampMs: nowMs, token: cancelled)
  }

  @objc private func handleDeleteTouchDown() {
    keyHapticFeedback.play()
    performDeleteBackward()
    startDeleteRepeat()
  }

  @objc private func handleDeleteTouchEnd() {
    stopDeleteRepeat()
  }

  @objc private func handleReturnTap() {
    textDocumentProxy.insertText("\n")
    updateAppearance()
  }

  @objc private func handleMentionTap() {
    textDocumentProxy.insertText("@")
    pushInsertedTextSegment("@")
    updateAppearance()
  }

  @objc private func handleUndoTap() {
    performUndoTextSegment()
  }

  @objc private func handleRedoTap() {
    performRedoTextSegment()
  }

  // MARK: - Text Helpers & Long-press Delete

  private func returnKeyTitle() -> String {
    switch textDocumentProxy.returnKeyType {
    case .send: return "发送"
    case .search, .google, .yahoo: return "搜索"
    case .go: return "前往"
    case .done: return "完成"
    case .next: return "下一项"
    default: return "换行"
    }
  }

  private func hasHostInputText() -> Bool {
    let before = textDocumentProxy.documentContextBeforeInput ?? ""
    let after = textDocumentProxy.documentContextAfterInput ?? ""
    return !before.isEmpty || !after.isEmpty
  }

  private func syncTextSegmentStacks(hasInputText: Bool) {
    let currentBefore = textDocumentProxy.documentContextBeforeInput ?? ""
    if let expected = expectedDocumentBeforeAfterUndoRedo {
      if currentBefore == expected {
        expectedDocumentBeforeAfterUndoRedo = nil
        lastObservedDocumentBefore = currentBefore
        return
      }
      if currentBefore == lastObservedDocumentBefore { return }
      expectedDocumentBeforeAfterUndoRedo = nil
    }
    if !hasInputText && currentBefore.isEmpty && lastObservedDocumentBefore.isEmpty {
      undoTextSegments.removeAll()
      redoTextSegments.removeAll()
    }
    lastObservedDocumentBefore = currentBefore
  }

  private func pushInsertedTextSegment(_ text: String) {
    guard !text.isEmpty else { return }
    undoTextSegments.append(text)
    if undoTextSegments.count > Constants.textSegmentStackLimit {
      undoTextSegments.removeFirst(undoTextSegments.count - Constants.textSegmentStackLimit)
    }
    redoTextSegments.removeAll()
    lastObservedDocumentBefore = textDocumentProxy.documentContextBeforeInput ?? ""
  }

  private func canUndoLatestTextSegment() -> Bool {
    guard let latest = undoTextSegments.last, !latest.isEmpty else { return false }
    let before = textDocumentProxy.documentContextBeforeInput ?? ""
    return before.hasSuffix(latest)
  }

  private func performUndoTextSegment() {
    guard let latest = undoTextSegments.last,
          canUndoLatestTextSegment() else {
      updateAppearance()
      return
    }
    let before = textDocumentProxy.documentContextBeforeInput ?? ""
    let expected = String(before.dropLast(latest.count))
    undoTextSegments.removeLast()
    redoTextSegments.append(latest)
    expectedDocumentBeforeAfterUndoRedo = expected
    for _ in 0..<latest.count {
      textDocumentProxy.deleteBackward()
    }
    updateAppearance()
  }

  private func performRedoTextSegment() {
    guard let latest = redoTextSegments.popLast(), !latest.isEmpty else {
      updateAppearance()
      return
    }
    let before = textDocumentProxy.documentContextBeforeInput ?? ""
    undoTextSegments.append(latest)
    expectedDocumentBeforeAfterUndoRedo = before + latest
    textDocumentProxy.insertText(latest)
    updateAppearance()
  }

  private func performDeleteBackward() {
    textDocumentProxy.deleteBackward()
    updateAppearance()
  }

  private func startDeleteRepeat() {
    stopDeleteRepeat()
    deleteRepeatTickCount = 0
    deleteRepeatTimer = Timer.scheduledTimer(withTimeInterval: 0.09, repeats: true) { [weak self] _ in
      guard let self else { return }
      self.deleteRepeatTickCount += 1
      if self.deleteRepeatTickCount < 5 { return }
      self.keyHapticFeedback.play()
      self.performDeleteBackward()
      if self.deleteRepeatTickCount > 18 {
        self.textDocumentProxy.deleteBackward()
      }
    }
  }

  private func stopDeleteRepeat() {
    deleteRepeatTimer?.invalidate()
    deleteRepeatTimer = nil
    deleteRepeatTickCount = 0
  }

  // MARK: - Animation Geometry & Thinking Bar

  private func applyAlpha(
    to target: UIView,
    visible: Bool,
    animated: Bool,
    duration: TimeInterval
  ) {
    let targetAlpha: CGFloat = visible ? 1 : 0
    guard animated, abs(target.alpha - targetAlpha) > 0.01 else {
      target.alpha = targetAlpha
      return
    }
    UIView.animate(
      withDuration: duration,
      delay: 0,
      options: [.allowUserInteraction, .beginFromCurrentState, .curveEaseOut],
      animations: { target.alpha = targetAlpha }
    )
  }

  private func applyVoiceButtonGeometry(
    targetSize: CGSize,
    targetCornerRadius: CGFloat,
    animated: Bool
  ) {
    let currentWidth = voiceButtonWidthConstraint?.constant ?? voiceButton.bounds.width
    let currentHeight = voiceButtonHeightConstraint?.constant ?? voiceButton.bounds.height
    let targetChanged =
      abs(currentWidth - targetSize.width) > 0.5 ||
      abs(currentHeight - targetSize.height) > 0.5 ||
      abs(voiceButton.layer.cornerRadius - targetCornerRadius) > 0.5

    let fromButton = layerGeometrySnapshot(for: voiceButton.layer)
    let fromProgRadius = thinkingProgressView.layer.presentation()?.cornerRadius ??
      thinkingProgressView.layer.cornerRadius

    voiceButtonWidthConstraint?.constant = targetSize.width
    voiceButtonHeightConstraint?.constant = targetSize.height

    UIView.performWithoutAnimation {
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      view.setNeedsLayout()
      view.layoutIfNeeded()
      voiceButton.layer.cornerRadius = targetCornerRadius
      thinkingProgressView.layer.cornerRadius = targetCornerRadius
      CATransaction.commit()
    }

    guard animated, targetChanged else { return }
    let targetBounds = voiceButton.layer.bounds
    let targetPosition = voiceButton.layer.position
    let duration: TimeInterval = 0.28
    let timing = CAMediaTimingFunction(controlPoints: 0.22, 0.0, 0.2, 1.0)
    addLayerAnim(to: voiceButton.layer, keyPath: "bounds", fromValue: NSValue(cgRect: fromButton.bounds), toValue: NSValue(cgRect: targetBounds), duration: duration, timing: timing, key: "bounds")
    addLayerAnim(to: voiceButton.layer, keyPath: "position", fromValue: NSValue(cgPoint: fromButton.position), toValue: NSValue(cgPoint: targetPosition), duration: duration, timing: timing, key: "pos")
    addLayerAnim(to: voiceButton.layer, keyPath: "cornerRadius", fromValue: fromButton.cornerRadius, toValue: targetCornerRadius, duration: duration, timing: timing, key: "radius")
    addLayerAnim(to: thinkingProgressView.layer, keyPath: "cornerRadius", fromValue: fromProgRadius, toValue: targetCornerRadius, duration: duration, timing: timing, key: "progRadius")
  }

  private func layerGeometrySnapshot(for layer: CALayer) -> LayerGeometrySnapshot {
    let presentation = layer.presentation()
    return LayerGeometrySnapshot(
      bounds: presentation?.bounds ?? layer.bounds,
      position: presentation?.position ?? layer.position,
      cornerRadius: presentation?.cornerRadius ?? layer.cornerRadius
    )
  }

  private func addLayerAnim(
    to layer: CALayer,
    keyPath: String,
    fromValue: Any,
    toValue: Any,
    duration: TimeInterval,
    timing: CAMediaTimingFunction,
    key: String
  ) {
    let anim = CABasicAnimation(keyPath: keyPath)
    anim.fromValue = fromValue
    anim.toValue = toValue
    anim.duration = duration
    anim.timingFunction = timing
    anim.fillMode = .removed
    layer.add(anim, forKey: key)
  }

  private func startThinkingProgressAnimation(width: CGFloat, animated: Bool) {
    guard !thinkingProgressView.isHidden else { return }
    thinkingProgressTargetWidth = width
    if thinkingStartedAtMs == nil {
      thinkingStartedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
    }
    if !thinkingProgressAnimating {
      thinkingProgressAnimating = true
      let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
        self?.updateThinkingProgress(animated: true)
      }
      thinkingProgressTimer = timer
      RunLoop.main.add(timer, forMode: .common)
    }
    updateThinkingProgress(animated: animated)
  }

  private func stopThinkingProgressAnimation() {
    guard thinkingProgressAnimating || thinkingProgressWidthConstraint?.constant != 0 else { return }
    thinkingProgressAnimating = false
    thinkingStartedAtMs = nil
    thinkingProgressTargetWidth = 0
    thinkingProgressTimer?.invalidate()
    thinkingProgressTimer = nil
    UIView.performWithoutAnimation {
      thinkingProgressWidthConstraint?.constant = 0
      voiceButton.layoutIfNeeded()
    }
  }

  private func updateThinkingProgress(animated: Bool) {
    let progress = thinkingProgressValue()
    let nextWidth = max(0, min(thinkingProgressTargetWidth, thinkingProgressTargetWidth * progress))
    let apply = {
      self.thinkingProgressWidthConstraint?.constant = nextWidth
      self.voiceButton.layoutIfNeeded()
    }
    if animated {
      UIView.animate(withDuration: 0.18, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState], animations: apply)
    } else {
      UIView.performWithoutAnimation(apply)
    }
  }

  private func thinkingProgressValue() -> CGFloat {
    let elapsed = thinkingElapsedSeconds()
    if elapsed <= 0 { return 0.08 }
    if elapsed < 0.7 { return CGFloat(0.10 + elapsed / 0.7 * 0.28) }
    if elapsed < 3.0 { return CGFloat(0.38 + (elapsed - 0.7) / 2.3 * 0.36) }
    if elapsed < 5.0 { return CGFloat(0.74 + (elapsed - 3.0) / 2.0 * 0.16) }
    return CGFloat(min(0.98, 0.90 + (elapsed - 5.0) / 15.0 * 0.08))
  }

  private func thinkingElapsedSeconds() -> Double {
    guard let startedAt = thinkingStartedAtMs else { return 0 }
    let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
    return max(0, Double(nowMs - startedAt) / 1000.0)
  }

  private func recordingHaloScale(_ level: CGFloat) -> CGFloat {
    if level >= 0.14 { return 1.00 }
    if level >= 0.045 { return 0.90 }
    if level >= 0.008 { return 0.78 }
    return 0.66
  }

  // MARK: - Polling & Timeouts

  private func startPolling() {
    stopPolling()
    pollTimer = Timer.scheduledTimer(withTimeInterval: Constants.pollIntervalSec, repeats: true) { [weak self] _ in
      self?.pollAll()
    }
    if let pollTimer {
      RunLoop.main.add(pollTimer, forMode: .common)
    }
    pollAll()
  }

  private func stopPolling() {
    pollTimer?.invalidate()
    pollTimer = nil
  }

  private func startStartTimeout() {
    stopStartTimeout()
    startTimeoutTimer = Timer.scheduledTimer(withTimeInterval: Constants.requestStartTimeoutSec, repeats: false) { [weak self] _ in
      guard let self, self.localPhase == .requesting else { return }
      self.sendTimestampCommand(
        type: "cancel",
        timestampMs: Int64(Date().timeIntervalSince1970 * 1000),
        token: self.activeToken
      )
      self.activeToken = ""
      self.localPhase = .idle
      self.currentAudioLevel = 0
      self.hostRequiresArm = true
      self.finishNotifyFeedback.notificationOccurred(.error)
      self.statusOverrideText = "启动超时，请点击激活录音卡"
      self.updateAppearance()
    }
  }

  private func stopStartTimeout() {
    startTimeoutTimer?.invalidate()
    startTimeoutTimer = nil
  }

  private func startTranscribingTimeout() {
    stopTranscribingTimeout()
    transcribingTimeoutTimer = Timer.scheduledTimer(withTimeInterval: Constants.transcribingTimeoutSec, repeats: false) { [weak self] _ in
      guard let self, self.localPhase == .transcribing else { return }
      self.activeToken = ""
      self.localPhase = .idle
      self.currentAudioLevel = 0
      self.finishNotifyFeedback.notificationOccurred(.error)
      self.statusOverrideText = "识别超时，请再说一次"
      self.updateAppearance()
    }
  }

  private func stopTranscribingTimeout() {
    transcribingTimeoutTimer?.invalidate()
    transcribingTimeoutTimer = nil
  }

  private func pollAll() {
    refreshKeyboardAccess()
    readHostStateSnapshot()
    readWaveformFrame()
    readResultPayload()
    updateAppearance()
  }

  // MARK: - App Group IPC

  private func refreshKeyboardAccess() {
    hasKeyboardAccess = hasFullAccess
  }

  private func sharedContainerURL() -> URL? {
    FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Constants.appGroupId)
  }

  private func sendTimestampCommand(type: String, timestampMs: Int64, token: String) {
    guard let dir = sharedContainerURL() else {
      localPhase = .idle
      statusOverrideText = "需要允许完全访问"
      updateAppearance()
      return
    }
    let payload: [String: Any] = [
      "type": type,
      "timestampMs": timestampMs,
      "sessionToken": token,
    ]
    guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []) else { return }
    let cmdURL = dir.appendingPathComponent("voice_keyboard_cmd.json")
    try? data.write(to: cmdURL, options: .atomic)
    CFNotificationCenterPostNotification(
      CFNotificationCenterGetDarwinNotifyCenter(),
      CFNotificationName(Constants.darwinCmdNotification as CFString),
      nil,
      nil,
      true
    )
  }

  private func registerDarwinObservers() {
    let center = CFNotificationCenterGetDarwinNotifyCenter()
    let observer = Unmanaged.passUnretained(self).toOpaque()
    for name in [
      Constants.darwinWaveNotification,
      Constants.darwinResultNotification,
      Constants.darwinStateNotification,
    ] {
      CFNotificationCenterAddObserver(
        center,
        observer,
        { _, obs, _, _, _ in
          guard let obs else { return }
          let vc = Unmanaged<KeyboardViewController>.fromOpaque(obs).takeUnretainedValue()
          DispatchQueue.main.async {
            vc.pollAll()
          }
        },
        name as CFString,
        nil,
        .deliverImmediately
      )
    }
  }

  private func readHostStateSnapshot() {
    guard hasKeyboardAccess,
          let dir = sharedContainerURL() else { return }
    let url = dir.appendingPathComponent("voice_keyboard_state.json")
    guard let data = try? Data(contentsOf: url),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      return
    }
    let snap = HostStateSnapshot(
      ready: (obj["ready"] as? Bool) ?? false,
      phase: (obj["phase"] as? String) ?? "idle",
      audioSource: (obj["audioSource"] as? String) ?? "none",
      sourceLabel: (obj["sourceLabel"] as? String) ?? "",
      canStartDirectly: (obj["canStartDirectly"] as? Bool) ?? false,
      supportsBleRealtime: (obj["supportsBleRealtime"] as? Bool) ?? false,
      deviceName: (obj["deviceName"] as? String) ?? "",
      audioLevel: CGFloat((obj["audioLevel"] as? NSNumber)?.doubleValue ?? 0.0),
      lastPcmAtMs: (obj["lastPcmAtMs"] as? NSNumber)?.int64Value ?? 0,
      updatedAtMs: (obj["updatedAtMs"] as? NSNumber)?.int64Value ?? 0
    )
    hostState = snap
    if localPhase == .recording && snap.audioLevel > 0 {
      currentAudioLevel = snap.audioLevel
      voiceWaveformView.audioLevel = snap.audioLevel
    }
    if snap.isFresh && snap.canStartDirectly && snap.phase == "idle" {
      hostRequiresArm = false
    }
  }

  private func readWaveformFrame() {
    guard hasKeyboardAccess,
          localPhase == .recording || localPhase == .requesting,
          let dir = sharedContainerURL() else { return }
    let fileURL = dir.appendingPathComponent("voice_keyboard_wave.bin")
    guard let data = try? Data(contentsOf: fileURL), data.count >= 52 else { return }
    var maxByte: UInt8 = 0
    for idx in 20..<52 {
      if data[idx] > maxByte { maxByte = data[idx] }
    }
    let level = max(CGFloat(maxByte) / 255.0, hostState?.audioLevel ?? 0.0)
    if level > 0.01 {
      currentAudioLevel = level
      voiceWaveformView.audioLevel = level
    }
  }

  private func readResultPayload() {
    guard hasKeyboardAccess,
          let dir = sharedContainerURL() else { return }
    let fileURL = dir.appendingPathComponent("voice_keyboard_result.json")
    guard let data = try? Data(contentsOf: fileURL),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      return
    }
    let updatedAtMs = (obj["updatedAtMs"] as? NSNumber)?.int64Value ?? 0
    guard updatedAtMs > lastHandledResultUpdatedAtMs || updatedAtMs == 0 else { return }

    let status = (obj["status"] as? String) ?? ""
    let token = (obj["sessionToken"] as? String) ?? ""
    let text = ((obj["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let err = (obj["error"] as? String) ?? ""
    let needsArm = (obj["needsForegroundArm"] as? Bool) ?? (status == "needs_arm")

    let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
    if updatedAtMs > 0 && (nowMs - updatedAtMs) > 20_000 && localPhase == .idle {
      return
    }

    switch status {
    case "recording":
      guard token.isEmpty || token == activeToken else { return }
      stopStartTimeout()
      if localPhase != .recording {
        localPhase = .recording
        statusOverrideText = nil
        finishNotifyFeedback.notificationOccurred(.success)
      }
      lastHandledResultUpdatedAtMs = updatedAtMs

    case "processing":
      guard token.isEmpty || token == activeToken else { return }
      stopStartTimeout()
      if localPhase != .transcribing {
        localPhase = .transcribing
        startTranscribingTimeout()
      }
      lastHandledResultUpdatedAtMs = updatedAtMs

    case "done":
      if !token.isEmpty && consumedTokens.contains(token) {
        return
      }
      if !token.isEmpty && !activeToken.isEmpty && token != activeToken {
        return
      }
      stopStartTimeout()
      stopTranscribingTimeout()
      localPhase = .idle
      currentAudioLevel = 0
      lastHandledResultUpdatedAtMs = updatedAtMs
      if !token.isEmpty {
        markTokenConsumed(token)
      }
      activeToken = ""
      if !text.isEmpty {
        textDocumentProxy.insertText(text)
        pushInsertedTextSegment(text)
        finishNotifyFeedback.notificationOccurred(.success)
        statusOverrideText = nil
      } else {
        finishNotifyFeedback.notificationOccurred(.warning)
        statusOverrideText = "没有识别到内容"
      }

    case "needs_arm":
      guard token.isEmpty || token == activeToken || localPhase != .idle else { return }
      stopStartTimeout()
      stopTranscribingTimeout()
      localPhase = .idle
      currentAudioLevel = 0
      hostRequiresArm = true
      activeToken = ""
      finishNotifyFeedback.notificationOccurred(.warning)
      statusOverrideText = err.isEmpty ? "请点击开启语音输入" : err
      lastHandledResultUpdatedAtMs = updatedAtMs

    case "error":
      guard token.isEmpty || token == activeToken || localPhase != .idle else { return }
      stopStartTimeout()
      stopTranscribingTimeout()
      localPhase = .idle
      currentAudioLevel = 0
      hostRequiresArm = needsArm
      activeToken = ""
      finishNotifyFeedback.notificationOccurred(.error)
      statusOverrideText = err.isEmpty ? "语音识别失败，请重试" : err
      lastHandledResultUpdatedAtMs = updatedAtMs

    case "idle":
      if localPhase == .requesting || localPhase == .transcribing {
        stopStartTimeout()
        stopTranscribingTimeout()
        localPhase = .idle
        currentAudioLevel = 0
      }
      hostRequiresArm = false
      lastHandledResultUpdatedAtMs = updatedAtMs

    default:
      break
    }
  }

  private func refreshConsumedTokens() {
    guard hasKeyboardAccess,
          let url = sharedContainerURL()?.appendingPathComponent(Constants.consumedTokensFileName),
          let data = try? Data(contentsOf: url),
          let list = try? JSONDecoder().decode([String].self, from: data) else {
      return
    }
    consumedOrder = Array(list.suffix(32))
    consumedTokens = Set(consumedOrder)
  }

  private func markTokenConsumed(_ token: String) {
    guard !token.isEmpty, !consumedTokens.contains(token) else { return }
    consumedTokens.insert(token)
    consumedOrder.append(token)
    if consumedOrder.count > 32, let oldest = consumedOrder.first {
      consumedOrder.removeFirst()
      consumedTokens.remove(oldest)
    }
    guard let url = sharedContainerURL()?.appendingPathComponent(Constants.consumedTokensFileName),
          let data = try? JSONEncoder().encode(consumedOrder) else { return }
    try? data.write(to: url, options: .atomic)
  }
}

// MARK: - SwiftUI Embedded Link Views (1:1 reai_mobile_app)

private struct ReAIKeyboardBrandLinkView: View {
  let url: URL

  var body: some View {
    Link(destination: url) {
      Color.clear
        .contentShape(Rectangle())
    }
    .accessibilityLabel("打开录音卡应用")
  }
}

private struct ReAIKeyboardVoiceLinkView: View {
  let darkMode: Bool
  let onTouchDown: () -> Void

  @State private var didTouchDown = false

  var body: some View {
    Link(destination: URL(string: "reai-mobile://keyboard/arm")!) {
      HStack(spacing: 10) {
        Image(systemName: "mic.fill")
          .font(.system(size: 30, weight: .semibold))
      }
      .foregroundColor(Color(uiColor: .label))
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(
        Capsule()
          .fill(Color(uiColor: darkMode ? .secondarySystemFill : .systemBackground))
      )
      .overlay(
        Capsule()
          .stroke(Color(uiColor: .separator).opacity(darkMode ? 0.28 : 0.18), lineWidth: 1)
      )
      .shadow(
        color: Color.black.opacity(darkMode ? 0.34 : 0.14),
        radius: 14,
        x: 0,
        y: 7
      )
      .accessibilityLabel("点击激活语音输入")
    }
    .simultaneousGesture(
      DragGesture(minimumDistance: 0)
        .onChanged { _ in
          guard !didTouchDown else { return }
          didTouchDown = true
          onTouchDown()
        }
        .onEnded { _ in
          didTouchDown = false
        }
    )
  }
}

private struct ReAIKeyboardAccessHintView: View {
  let url: URL
  let settingsURL: URL?

  var body: some View {
    HStack(spacing: 0) {
      Link(destination: url) {
        HStack(spacing: 6) {
          Image(systemName: "info.circle")
            .font(.system(size: 15, weight: .medium))
            .foregroundColor(Color(uiColor: .systemBlue))
          Text("启用完全访问以继续")
            .font(.system(size: 13, weight: .medium))
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .foregroundColor(Color(uiColor: .label))
          Spacer(minLength: 6)
          Text("前往开启")
            .font(.system(size: 12, weight: .semibold))
            .foregroundColor(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color(uiColor: .systemBlue))
            .clipShape(Capsule())
        }
        .padding(.horizontal, 8)
      }
      if let settingsURL {
        Link(destination: settingsURL) {
          Image(systemName: "gearshape.fill")
            .font(.system(size: 15, weight: .medium))
            .foregroundColor(Color(uiColor: .secondaryLabel))
            .frame(width: 40, height: 40)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("直接打开系统设置")
      }
    }
  }
}
