/// 音频来源推断（真实对话 vs 疑似短视频/抖音/视频号/外放媒体）。
///
/// 遵循真实性红线：不武断断言，高精确率保守标记，无法确认时归为 `conversation` 或 `uncertain`。
library;

class AudioSourceKind {
  const AudioSourceKind._();

  static const String conversation = 'conversation';
  static const String media = 'media';
  static const String uncertain = 'uncertain';

  static String normalize(String? raw) {
    final v = raw?.trim().toLowerCase() ?? '';
    switch (v) {
      case 'media':
      case 'suspected_media':
      case 'short_video':
      case 'video':
      case 'broadcast':
      case 'podcast':
      case 'douyin':
      case 'channels':
        return media;
      case 'uncertain':
      case 'unknown':
        return uncertain;
      default:
        return conversation;
    }
  }

  static bool isMedia(String? raw) => normalize(raw) == media;

  static String badgeLabel(String? raw) => isMedia(raw) ? '疑似视频/媒体' : '';
}

class AudioSourceClassifier {
  const AudioSourceClassifier._();

  static final List<({RegExp pattern, String label, bool strongSingle})>
  _mediaCues = [
    (
      pattern: RegExp(
        r'这里是[^\s，,。.!！？]{1,12}(?:情报局|频道|电台|播客|课堂|说车|评测|讲堂)',
      ),
      label: '频道自报开场/收尾',
      strongSingle: true,
    ),
    (
      pattern: RegExp(r'关注我[^\n]{0,12}(?:分享|更新|了解更多|带你)'),
      label: '关注引导话术',
      strongSingle: true,
    ),
    (
      pattern: RegExp(r'据视频介绍'),
      label: '视频转述/旁白口吻',
      strongSingle: true,
    ),
    (
      pattern: RegExp(r'给大家介绍这款'),
      label: '带货/评测开场话术',
      strongSingle: true,
    ),
    (
      pattern: RegExp(r'看完我的解读|点赞收藏|一键三连|点击下方[^\n]{0,8}小黄车'),
      label: '短视频互动引导',
      strongSingle: true,
    ),
    (
      pattern: RegExp(r'没想到有人直接把'),
      label: '短视频资讯钩子',
      strongSingle: false,
    ),
    (
      pattern: RegExp(r'(?:整整)?小了\s*\d+\s*倍|速度快\s*\d+\s*倍'),
      label: '科技短视频解说句式',
      strongSingle: false,
    ),
    (
      pattern: RegExp(r'关注我|点赞|评论区|主页|下期见|本期视频|欢迎来到|小黄车|家人们|点击关注'),
      label: '短视频高频互动词',
      strongSingle: false,
    ),
    (
      pattern: RegExp(r'最后还是要提醒一下|看完之后|记得转发'),
      label: '短视频收尾口吻',
      strongSingle: false,
    ),
  ];

  static final RegExp _conversationCounterCue = RegExp(
    r'你帮我|我希望你能|喂[，,\s]*老板|咱俩|我开个会|发给我|我想做(?:一个)?视频|视频演示|视频生成|视频模型|挂一个视频|我跟你说|我说明白了吗|语音转文本给你发|我想问一下|咱们|你发给我|拜拜',
  );

  /// 基于上下文文本与说话人/声纹特征，保守推断是否疑似短视频/媒体外放。
  static ({String audioSource, String reason}) classify({
    required String text,
    List<String> speakers = const [],
    int turnCount = 1,
    bool hasKnownRosterSpeaker = false,
    bool hasUserSelfSpeaker = false,
  }) {
    final normalized = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (normalized.isEmpty) {
      return (audioSource: AudioSourceKind.conversation, reason: '');
    }

    if (_conversationCounterCue.hasMatch(normalized)) {
      return (audioSource: AudioSourceKind.conversation, reason: '');
    }

    final distinctSpeakers = {
      for (final s in speakers)
        if (s.trim().isNotEmpty && s.trim() != '未区分') s.trim(),
    };
    if (hasUserSelfSpeaker && turnCount >= 2 && distinctSpeakers.length >= 2) {
      return (audioSource: AudioSourceKind.conversation, reason: '');
    }
    if (hasKnownRosterSpeaker && distinctSpeakers.length >= 2 && turnCount >= 3) {
      return (audioSource: AudioSourceKind.conversation, reason: '');
    }

    final matchedLabels = <String>[];
    var strongHit = false;
    for (final cue in _mediaCues) {
      if (cue.pattern.hasMatch(normalized)) {
        matchedLabels.add(cue.label);
        if (cue.strongSingle) strongHit = true;
      }
    }

    if (matchedLabels.isEmpty) {
      return (audioSource: AudioSourceKind.conversation, reason: '');
    }

    // 本人声纹在场时提高门槛：除非明确出现强短视频旁白+无双向互动，否则不误判为媒体
    if (hasUserSelfSpeaker && matchedLabels.length < 2) {
      return (audioSource: AudioSourceKind.conversation, reason: '');
    }

    if (strongHit || matchedLabels.length >= 2) {
      return (
        audioSource: AudioSourceKind.media,
        reason: matchedLabels.take(2).join('、'),
      );
    }

    return (audioSource: AudioSourceKind.conversation, reason: '');
  }
}
