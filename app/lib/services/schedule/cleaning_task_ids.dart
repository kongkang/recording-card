/// 清洗任务 id。放在独立文件里，避免调度器和 AppStore 互相引用。
library;

class CleaningTaskIds {
  static const short = 'clean.short';
  static const medium = 'clean.medium';
  static const long = 'clean.long';
  static const rollingHandler = 'rolling_clean';
  static const organizeHandler = 'organize_pass';

  static const mediumPrompt =
      '你是录音多轮整理的中轮。输入是短轮已经整理好的阶段，不是原始逐句。'
      '同一持续讨论/任务/通话的相邻阶段可归拢合并；但独立切换的新项目、新通话或不同音频来源（尤其是 audioSource="media" 的疑似短视频/抖音/视频号外放）严禁与真实对话合并。'
      '合并多段时必须重写覆盖全部源段的 title、brief/summary 与 overview，严禁使用"嗯，好的"等口水/应答词或仅用首段标题；独立的 1~2 句无实质意义碎语标为 lowValue=true。';

  static const longPrompt =
      '你是录音多轮整理的长轮。输入是中轮已经整理好的阶段，不是两小时原始逐句。'
      '在不编造事实的前提下，将处于同一主题或连续会议的相邻阶段归拢整理；不同独立项目、场景切换及 audioSource="media" 的疑似视频/媒体外放严禁与真实对话硬合并。'
      '每次合并必须同步更新涵盖全貌的 title、brief/summary 与 overview，严禁单字或口水应答标题；独立无意义的短句标为 lowValue=true。';

  static const all = [short, medium, long];
}
