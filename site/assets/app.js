(function () {
  var HERO_SEGMENTS = {
    zh: [
      { text: '别再 ' },
      { text: '边听边记', strike: true },
      { text: '，', br: true },
      { text: '专心聊，它替你 ' },
      { text: '记住', em: true },
      { text: '。' }
    ],
    en: [
      { text: 'Stop ' },
      { text: 'scrambling for notes', strike: true },
      { text: '.', br: true },
      { text: 'Just ' },
      { text: 'talk', em: true },
      { text: ' — it remembers.' }
    ]
  };

  var I18N = {
    zh: {
      pageTitle: '录音卡',
      brandName: '录音卡',
      navWhat: '能帮你做什么',
      navApp: 'App 界面',
      navDetails: '省心细节',
      navChangelog: '更新日志',
      navFaq: '常见问题',
      navDemo: '视频演示',
      s2bEyebrow: 'WATCH IT WORK',
      s2bTitle: '真实界面，点开就看。',
      s2bDesc: '下面每一段都来自 App 的真实界面——悬停看封面，点击播放。',
      d1Title: '开会见客，只管专心聊',
      d1Desc: '录音卡在桌上自动记录，每满 1 分钟，手机上就多一段整理好的文字；会开完，稿子也差不多齐了。',
      d2Title: '散会 30 秒，纪要就绪',
      d2Desc: '勾选刚聊的几段，一键生成结构化总结——概览、要点、待办，直接转给同事。',
      d3Title: '两个人对谈，发言各自成段',
      d3Desc: '谁说的哪句，按人分好段；现场拍的照片自动贴回那一刻的对话。人名先标「推测」，等你确认。',
      d4Title: '断网，照样出稿',
      d4Desc: '转写引擎就装在手机里，没网也能把话变成字；原始录音只留在本机。',
      d5Title: '原声完整保留，按句回听',
      d5Desc: '看的是清爽重点，留的是完整原话——点哪句，跳哪句。',
      d6Title: '一天的叮嘱，整理成一张清单',
      d6Desc: '在时间线点「整理今天」，把几次对话里的待办列到一起。记不清细节，点时间看原话。',
      d7Title: '医嘱、交代，自动成清单',
      d7Desc: '复查回来打开一看，该做的事一条条列好，不易漏。',
      d8Title: '几小时的课，重点自己浮出来',
      d8Desc: '信息点带溯源，点一下回到老师原话；复习不用重听整节课。',
      d9Title: '采访素材，秒级回放',
      d9Desc: '长录音按句定位，金句随点随听；整理完一键导出 PDF、Markdown 或 Word。',
      d10Title: '开箱到出稿，只要一分钟',
      d10Desc: '自动扫描连接、按下开关就录；第一段文字稿很快出现在手机上。',
      demoHint: '点击播放 · 有声音',
      navCta: '早鸟登记',
      heroKicker: '录音卡 · 早鸟预约开放',
      heroLead: '开会、见客户、上课，一次录音存成一条。想回顾一整天，打开时间线就能按话题整理决定和待办。',
      heroCtaPrimary: '免费加入早鸟 →',
      heroCtaSecondary: '看 App 界面',
      androidDownload: '下载 Android APK (v1.0.9)',
      heroPerk: '早鸟福利：免费登记赠至少 1 个月会员 · 抽实体录音卡（价值 ¥1,000）',
      meta1: '录音留在自己手机里',
      meta2: '不掏手机盲按即用',
      meta3: '支持 iPhone · Android · Watch',
      stageLabel: '按键体验 · 点一下试试',
      capsuleStatus: '录音中',
      islandIdle: '正在记录对话',
      islandListening: '正在听你问：前几天看的电影叫什么？',
      islandMarkedPrefix: '已记重点 · ',
      pressHint: '不用掏手机 →',
      btnMark: '按一下 · 记重点',
      btnCmd: '按住问 · 查记忆',
      pushPromptBadge: '试试',
      pushPromptText: '点上面两个按钮：按一下随手记重点，按住直接问以前聊过的事。',
      pushMarkBadge: '记重点',
      pushMarkText: '已在 {time} 记下重点，今晚整理小结会重点留意这一段。',
      pushABadge: '收到',
      pushAText: '我现在就去查一下，找到和你说。',
      pushBBadge: '找到了',
      pushBText: '找到了，是《007黄金眼》，前天周三下午看的，你还吃了爆米花。',
      s1Eyebrow: 'WHAT IT DOES',
      s1Title: '聊完就忘、几小时录音懒得重听？交给它。',
      s1Desc: '不用改变说话习惯，也不用会后熬夜补纪要。',
      w1Title: '开会见客，只管专心聊',
      w1Desc: '不用低头打字，也不用刻意掏手机点录音。聊完自动理出重点与待办，谁说了什么随时查原话。',
      w2Title: '拍张白板，自动对上当时的话',
      w2Desc: '开会拍投影、上课拍板书，照片自动贴进那一刻的对话里，回头复盘一目了然。',
      w3Title: '忘了细节，按住问一句就有',
      w3Desc: '想不起前几天聊过的报价、医嘱或电影名？按住卡片问一句，答案直接推到手机上。',
      s2Eyebrow: 'IN THE APP',
      s2Title: '不用翻几小时录音，打开就是结论。',
      s2Desc: '点选场景，看看每天说的话怎么变成好用的记录。',
      t1Title: '按天排好，一眼看清',
      t1Desc: '一天聊了几场、每场讲了什么，点开两行就看清；未归类的照片随时分拣。',
      t1Cap: '每天的对话按时间清晰排列',
      t2Title: '谁说了什么，照片就在旁边',
      t2Desc: '按人分好自然段，人名未确认前标「推测」；当时拍的画面自动贴进那一刻的对话里。',
      t2Cap: '对话与现场画面按时刻自动对齐',
      t3Title: '结论、脉络与待办，一键发走',
      t3Desc: '勾选几段就能汇总概览、逻辑脉络与行动项，随时点回原话核对，支持导出 PDF、Word 或长图。',
      t3Cap: '概览、逻辑脉络与待办随时核对',
      t4Title: '原声完整保留，点哪句听哪句',
      t4Desc: '平时看去掉口头禅的清爽文本；拿不准细节时切到原始记录，点任意一句直接回听当时原声。',
      t4Cap: '点任意一句，直接回听当时原声',
      t5Title: '连上就录，锁屏也能看状态',
      t5Desc: '打开开关即刻省电记录，灵动岛与锁屏实况随时可见；万一断连，手机自动无缝接上。',
      t5Cap: '硬件状态同步锁屏实况卡片',
      s3Eyebrow: 'BUILT AROUND YOU',
      s3Title: '顺着你的习惯，守住你的隐私。',
      s3Desc: '好的工具不抢戏——需要时稳稳接住，平时几乎感觉不到它的存在。',
      v1Tag: 'PRIVACY FIRST',
      v1Title: '录音留在手机里，不上云',
      v1Desc: '语音在你的手机本地转成文字，原始录音默认不上传服务器，聊什么都安心。',
      v2Tag: 'ALWAYS READY',
      v2Title: '不费手机电，断连也不漏话',
      v2Desc: '平时由录音卡省电记录，手机不发热；万一卡片没电或走远断连，手机会自动接上。',
      v3Tag: 'VERIFIABLE',
      v3Title: '只要原文，还是顺便整理？',
      v3Desc: '打开「只要原文」，保留转写原话。需要整理时，可分别开启自动润色和自动总结。',
      v4Tag: 'FLEXIBLE',
      v4Title: '多设备随手记，不锁定硬件',
      v4Desc: '用录音卡、手机、Apple Watch 或 Omi 记录。默认一次录音存一条，想回顾全天时可在设置里体验时间线。',
      clEyebrow: 'CHANGELOG',
      clTitle: '更新日志',
      clDesc: '持续打磨长录音转写、多设备协同与日常整理体验。',
      clTagLatest: '最新版本',
      clTagBeta: '首发公测',
      cl109Title: '按次录音与简洁时间线',
      cl109Item1: '新用户默认使用「按需录音」，从开始到停止就是一条记录。老用户保留原来的录音模式和转写偏好。',
      cl109Item2: '在设置里体验「时间线」，点时间核对两次对话，再启用简洁首页。打开就能看到今天的录音，也可以随时展开完整时间线。',
      cl109Item3: '点「整理今天」，Gemini 会把分散的对话按话题归到一起，列出最新决定、变更和待办。点时间就能核对原话。',
      cl109Item4: '确认范围后才会通过外脑发送转写文字和时间，消耗外脑积分。音频、照片和声纹留在本机。转写没变，直接查看上次结果。',

      cl108Title: '按需录音、原文转写与历史修复',
      cl108Item1: '新增「按需录音」。从开始到停止，一次录音显示为一条，长录音也能连续回听。更新后默认保留时间线。',
      cl108Item2: '设置首页就能打开「只要原文」，同时关闭自动润色和自动总结。两项也可独立开关，更多选项移到「高级设置」。',
      cl108Item3: '修复启动时可能覆盖历史总结、照片关联和说话人信息的问题，避免把仍有正文的旧录音误判为静音。',
      cl107Title: '点一机配网与升级体验优化、无意义碎碎念默认隐藏与删除',
      cl107Item1: '温和清晰的设备提示：全面替换 Wi-Fi 配网、固件升级与设备设置中的刺眼红色报错；Wi-Fi 扫描受阻时明确提示仅支持 2.4GHz Wi-Fi，暂无法升级时清楚说明设备本身没有故障、可正常使用。',
      cl107Item2: '修复配网与 Wi-Fi 固件升级卡顿：修复卡片 AP 未就绪及旧固件不支持读取已存凭据（错误码 1）导致的扫描失败、转圈不退和重复刷新，并支持自动回落本机已存 Wi-Fi 凭据完成升级。',
      cl107Item3: '时间轴更干净：默认隐藏「无意义碎碎念」试麦与零碎静音片段（可在设置中按需开启），展开后支持单条或全部确认删除并同步清理独立录音文件。',
      cl106Title: '固件升级全流程自动化与电量安全保护',
      cl106Item1: '首页新增固件修复提醒：检测到旧版关键固件时直接提示一键修复，常规更新可按需忽略。',
      cl106Item2: '升级前自动只读备份与低电量保护：升级前自动校验并只读备份卡内未同步录音，不删卡上原件；新增用户可选「充电时自动升级」（默认关闭，需充电且电量 ≥ 50% 才触发，防止峰值电流掉电）。',
      cl106Item3: '新增异常自动脱敏诊断上报（可在设置中关闭）：固件升级、备份或同步失败时自动上传脱敏运行日志，绝不包含原始音频或转写内容。',
      cl105Title: '录音卡固件更新改用主站',
      cl105Item1: '一代和二代录音卡从主站查询各自最新的正式固件。二代主控与 Wi-Fi 模块分别检查版本。',
      cl105Item2: '如果清单获取失败，或下载地址与版本不匹配，升级会停止并提示重试。已设置的录音接收地址保持不变。',
      cl104Title: '摇一摇快速反馈、运行日志上报与长语音需求提交',
      cl104Item1: '摇一摇随时反馈与首次引导：新版首次打开将提示快捷方式，使用中遇到问题只需使劲摇一摇手机即可随时弹出反馈界面；也可随时在「设置」顶部进入「内容反馈」。',
      cl104Item2: 'Bug 反馈必带运行与报错日志：自动采集脱敏后的操作与异常日志（支持提交前预览），并支持按需勾选上传指定录音的原始转写或原始音频以协助定位。',
      cl104Item3: '新需求长语音反馈：支持文字描述或按住语音按钮连续讲述想法（最长 5 分钟），自动转写并将原始音频与转写文本一并发送至官方反馈后台。',
      cl103Title: '录音开头的转写与蓝牙重连提示',
      cl103Item1: '改善开头说话较轻时首句容易漏转的问题。',
      cl103Item2: '蓝牙重连后开始重新取回录音时，清除上次的超时提示。如果再次失败，显示本次原因。',
      cl102Title: 'ReAI-v2 录音取回与本地转写',
      cl102Item1: '修复旧固件的录音目录读取。使用主控 0.2.0 时，安卓会阻止可能提前删除原件的蓝牙取回，并在应用内提示。',
      cl102Item2: '取回中断后保留已接收的音频。模型就绪后，即使已断开录音卡，也可继续转写已完整保存在手机上的录音。',
      cl10102Title: '专业应用（Agent-App）与「销售助手」上线',
      cl10102Item1: '独立专业应用扩展平台：时间轴「总结」旁新增「+ 应用」，支持安装官方已审核的解耦应用包（配置 + 云端提取 + 离线沙箱界面），并可在设置中管理或设为默认首页。',
      cl10102Item2: '首发「销售助手」应用包：基于真实录音自动提取销售跟进待办与时间戳，支持客户文件夹归类、周日历排期与原声秒级回听。',
      cl10102Item3: '原生融合与宿主抽屉设置：应用全宽融入录音卡暖白界面，提供宿主级原生底部抽屉（可配提取提示词、自动提取开关与重点抓取动作标签）。',
      cl10102Item4: '体验与交互打磨：优化二级页返回时的列表滚动位置保持、时间轴首屏结论速览卡片以及设置页开发者入口布局。',
      cl101Title: '长语音与大文件转录体验全面提升',
      cl101Item1: '长录音与大文件稳定出稿：支持数小时会议、课程和大体积录音文件完整转成文字，中途不易中断或超时。',
      cl101Item2: '锁屏与切后台也能持续整理：结束录音后即便锁屏或切去回复消息，应用仍会稳定完成剩余语音转录，不错过任何一段对话。',
      cl101Item3: 'Android 语音识别更连贯完整：改善长段连续讲话在停顿处容易被截断的问题，成稿文字更完整自然。',
      cl101Item4: '标题与话题分段更清晰：过滤无意义口水词标题，按话题自动切分段落并标注来源，时间轴更好翻阅。',
      cl100Title: '首发公测版本上线',
      cl100Item1: '多设备随身记录：支持录音卡、点一机、手机本机、Apple Watch 及多款随身录音硬件，统一归入每日时间轴。',
      cl100Item2: '本地离线转写与说话人区分：录音默认留在手机本地转文字，自动区分不同说话人并支持一键命名。',
      cl100Item3: '结构化总结与多格式导出：一键汇总概览、逻辑脉络与行动项，支持按句回听原声并导出 PDF、Word、Markdown 或长图。',
      cl100Item4: '双端体验通道开放：提供 Android APK 直接下载与 iOS TestFlight 公开体验。',
      s4Eyebrow: 'FAQ',
      s4Title: '常见问题',
      fq1: '整天开着录音，手机会跟着耗电发热吗？',
      fa1: '不会。连着录音卡时只由卡片自己录音，手机麦克风完全休息，平时几乎感觉不到耗电。',
      fq2: '我的录音安全吗？别人能听到吗？',
      fa2: '原始录音保存在你自己的手机里，转文字也在本地完成，音频默认不上传云端。你随时可以在手机里单条或全部删除。',
      fq3: '飞机上、地下室这种没网的地方能用吗？',
      fa3: '能。录音和转文字都不依赖网络；等回到有网的地方，再自动帮你生成总结。',
      fq4: '还没有实体录音卡，能先用起来吗？',
      fa4: '可以。App 支持直接用手机或 Apple Watch 录音（手表轻敲两下就能随手记重点），也兼容 Omi 随身录音器；以后拿到录音卡连上就能接着用。',
      fq5: '早鸟登记收费吗？有什么福利？',
      fa5: '完全免费。正式上线后，所有早鸟登记用户都会获赠至少 1 个月会员，并自动参与抽取实体录音卡（价值 ¥1,000）。',
      wlTitle: '填写邮箱 · 获取 TestFlight 体验',
      wlDesc: '输入你的 Apple ID 或常用邮箱完成验证，无需兑换码即可直达 TestFlight 安装，并同步发送指引邮件与早鸟福利。',
      wlEmailPlaceholder: '你的 Apple ID 或常用邮箱，例如 you@icloud.com',
      wlSubmit: '获取验证码',
      wlPerk1: '赠送至少 1 个月正式版会员',
      wlPerk2: '自动参与抽取实体录音卡（价值 ¥1,000）',
      wlErrEmail: '请输入有效的邮箱地址',
      wlDoneTitle: '已加入早鸟名单',
      wlDoneDesc: '已登记 {email}（{platform}）。',
      wlReset: '更换邮箱重新登记',
      modalTitle: '获取 TestFlight 体验与早鸟福利',
      modalLead: '填写 Apple ID 或常用邮箱并完成验证码校验：iOS 立即获取免兑换码 TestFlight 安装链接与指引邮件，同步锁定至少 1 个月会员与实体录音卡抽奖资格（价值 ¥1,000）。',
      footCopy: '© 2026 ReAI · 录音卡',
      footPrivacy: '隐私政策',
      footSupport: '技术支持',
      hwName: '录音卡'
    },
    en: {
      pageTitle: 'AI Card — Just talk, it remembers',
      brandName: 'AI Card',
      navWhat: 'What it does',
      navApp: 'The App',
      navDetails: 'Why it fits',
      navChangelog: 'Changelog',
      navFaq: 'FAQ',
      navDemo: 'Videos',
      s2bEyebrow: 'WATCH IT WORK',
      s2bTitle: 'Real screens, one click away.',
      s2bDesc: 'Every clip below comes from the actual app — hover for a preview, click to play.',
      d1Title: 'Meetings run themselves',
      d1Desc: 'Keep the card on the table and just talk. Every minute, another tidy block of notes appears on your phone.',
      d2Title: 'Minutes, thirty seconds after',
      d2Desc: 'Pick the recent clips, tap once, and get a structured summary with key points and action items.',
      d3Title: 'Two speakers, cleanly split',
      d3Desc: 'Lines are grouped by speaker and photos slot back into the moment. Names start as a guess until you confirm.',
      d4Title: 'Works offline',
      d4Desc: 'The transcription engine runs on your phone — no network needed, and audio never leaves the device.',
      d5Title: 'Full audio, sentence-level replay',
      d5Desc: 'Clean summaries up front, complete recordings behind. Tap any line to hear that exact moment.',
      d6Title: 'One list for the day',
      d6Desc: 'Choose Organize Today in Timeline to bring tasks from several conversations together. Tap a timestamp to check the wording.',
      d7Title: "Doctor's orders, auto-listed",
      d7Desc: 'After the clinic, open the app — everything to do is already laid out.',
      d8Title: 'Hours of class, key points first',
      d8Desc: 'Key points link back to the exact words. No more re-listening to whole lectures.',
      d9Title: 'Interview tapes, instant replay',
      d9Desc: 'Jump to any sentence in long recordings, then export to PDF, Markdown or Word.',
      d10Title: 'Unbox to first draft in a minute',
      d10Desc: 'Scan, connect, press record — the first block of text shows up on your phone shortly.',
      demoHint: 'Click to play · sound on',
      navCta: 'Join Waitlist',
      heroKicker: 'AI Card · Early-Bird Open',
      heroLead: 'Keep each meeting, client call, or lecture in one recording. Open Timeline to group decisions and tasks from across the day by topic.',
      heroCtaPrimary: 'Join Free Waitlist →',
      heroCtaSecondary: 'See the App',
      androidDownload: 'Download Android APK (v1.0.9)',
      heroPerk: 'Early-Bird Perks: Free signup · 1+ month membership · Win a physical AI Card (worth ¥1,000)',
      meta1: 'Audio stays on your phone',
      meta2: 'Press without unlocking',
      meta3: 'iPhone · Android · Watch',
      stageLabel: 'Try it · Tap a button',
      capsuleStatus: 'Recording',
      islandIdle: 'Recording conversation',
      islandListening: 'Listening: What movie did we watch Wednesday?',
      islandMarkedPrefix: 'Marked · ',
      pressHint: 'Keep phone in pocket →',
      btnMark: 'Press · Mark moment',
      btnCmd: 'Hold · Ask memory',
      pushPromptBadge: 'TRY',
      pushPromptText: 'Tap a button above: press once to mark a key moment, or hold to ask about past conversations.',
      pushMarkBadge: 'MARKED',
      pushMarkText: 'Marked {time} — this part will be highlighted in your notes tonight.',
      pushABadge: 'REPLY',
      pushAText: 'Looking that up for you now — one second.',
      pushBBadge: 'FOUND',
      pushBText: 'It was "GoldenEye (007)" on Wednesday afternoon — and you got popcorn.',
      s1Eyebrow: 'WHAT IT DOES',
      s1Title: 'Walk out of a meeting and already forget half of it?',
      s1Desc: 'Keep talking as you always do. No typing, no late-night catch-up.',
      w1Title: 'Stay present in every conversation',
      w1Desc: 'No looking down to type or pulling out your phone to hit record. Get clear takeaways, action items, and exact quotes when you finish.',
      w2Title: 'Snap a whiteboard, matched to the moment',
      w2Desc: 'Take photos of slides or notes during a meeting or class. Each photo lands right next to what was being said at that moment.',
      w3Title: 'Forgot a detail? Hold and ask',
      w3Desc: 'Can\'t recall last week\'s quote, doctor\'s note, or movie title? Hold the card button and ask — the answer pops up on your phone.',
      s2Eyebrow: 'IN THE APP',
      s2Title: 'Skip hours of playback. Open straight to the point.',
      s2Desc: 'Pick a view to see how everyday conversations turn into notes you actually use.',
      t1Title: 'Organized by day, clear in two lines',
      t1Desc: 'See every conversation of the day at a glance, with unsorted photos ready to file anytime.',
      t1Cap: 'Daily conversations sorted cleanly',
      t2Title: 'Grouped by speaker, photos right inline',
      t2Desc: 'Turns are grouped naturally (labeled "Inferred" until confirmed), with photos placed right beside what was said.',
      t2Cap: 'Dialogue and photos aligned by moment',
      t3Title: 'Takeaways, structure & to-dos, ready to share',
      t3Desc: 'Combine any recordings into an overview, logic map, and action items — check source quotes or export PDF, Word, and image.',
      t3Cap: 'Overview, logic flow, and action items',
      t4Title: 'Original audio kept, tap any line to replay',
      t4Desc: 'Read clean notes first, and tap any sentence in the raw view whenever you want to hear the exact recording.',
      t4Cap: 'Tap any sentence to replay original audio',
      t5Title: 'Flip to record, visible right on Lock Screen',
      t5Desc: 'Start low-power capture in one tap with Live Activity on your Lock Screen — and automatic phone failover if disconnected.',
      t5Cap: 'Card status synced with Lock Screen Live Activity',
      s3Eyebrow: 'BUILT AROUND YOU',
      s3Title: 'Follows your habits. Keeps your privacy.',
      s3Desc: 'Good tools stay out of your way — ready when you need them, invisible when you don\'t.',
      v1Tag: 'PRIVACY FIRST',
      v1Title: 'Recordings stay on your phone',
      v1Desc: 'Speech turns into text right on your phone. Your original audio stays off our servers by default.',
      v2Tag: 'ALWAYS READY',
      v2Title: 'Saves phone battery, never drops a word',
      v2Desc: 'The card records efficiently without heating up your phone. If it runs out of battery or disconnects, your phone steps in seamlessly.',
      v3Tag: 'VERIFIABLE',
      v3Title: 'Keep the transcript or tidy it up',
      v3Desc: 'Choose Transcript Only for the original wording. Turn automatic editing and summaries on or off independently.',
      v4Tag: 'FLEXIBLE',
      v4Title: 'Card, phone, watch, or your own gear',
      v4Desc: 'Record with your card, phone, Apple Watch, or Omi. Each session gets its own entry. Try Timeline in Settings to review the day.',
      clEyebrow: 'CHANGELOG',
      clTitle: 'Changelog',
      clDesc: 'Continuous improvements to long-recording transcription, multi-device sync, and daily notes.',
      clTagLatest: 'Latest',
      clTagBeta: 'Initial Beta',
      cl109Title: 'One entry per recording and a simpler Timeline',
      cl109Item1: 'New users start in On Demand. Each session appears as one recording. Existing users keep their recording mode and transcription settings.',
      cl109Item2: 'Try Timeline in Settings. Tap a timestamp to compare two conversations, then turn on the simpler Today view. You can open the full Timeline at any time.',
      cl109Item3: 'Choose Organize Today to group conversations by topic with Gemini. See the latest decisions, changes, and tasks, then tap a timestamp to check the original words.',
      cl109Item4: 'Review the selection before sending transcript text and timestamps through Wainao. This uses Wainao credits. Audio, photos, and voiceprints stay on your device. If nothing changed, you can reopen the last result.',

      cl108Title: 'On-demand recording, original transcripts, and history fixes',
      cl108Item1: 'Choose On Demand to keep each recording in one entry, with continuous playback even for long sessions. Timeline stays the default after updating.',
      cl108Item2: 'Transcript Only turns off automatic editing and summaries. You can also switch each one on or off in Settings. More options are under Advanced Settings.',
      cl108Item3: 'Fixed startup issues that could overwrite past summaries, linked photos, and speaker names. Older recordings with text are no longer mistaken for silence.',
      cl107Title: 'Smoother Wi-Fi & Firmware UX, Default-Hidden & Deletable Chatter',
      cl107Item1: 'Calm device notices: Replaced alarming red error banners across Wi-Fi setup, firmware updates, and device settings. Wi-Fi scan guidance clearly states 2.4GHz support, and blocked updates reassure that the hardware has no fault.',
      cl107Item2: 'More reliable Wi-Fi & OTA updates: Fixed AP readiness waits, legacy credential-list errors (code 1), stuck scan spinners, and added automatic fallback to locally cached Wi-Fi credentials during Wi-Fi firmware upgrades.',
      cl107Item3: 'Cleaner timeline: Low-value chatter ("meaningless muttering") is now hidden by default (toggleable in Settings) and supports single or bulk deletion with confirmation and safe cleanup of standalone recordings.',
      cl106Title: 'Automated firmware repair, pre-OTA backup & safe charging auto-update',
      cl106Item1: 'Home firmware banner: prompts one-tap repair for older critical firmware and dismissible notices for routine updates.',
      cl106Item2: 'Read-only pre-OTA backup & battery guard: backs up unsynced card audio with SHA-256 without deleting card originals; adds opt-in charging auto-update (off by default, requires charging and ≥ 50% battery).',
      cl106Item3: 'Optional redacted auto-diagnostics: uploads sanitized error logs on OTA, backup, or sync failures with zero raw audio or transcripts.',
      cl105Title: 'Recorder firmware updates now use the primary server',
      cl105Item1: 'Each recorder checks the primary server for the latest official release. Second-generation cards check the main controller and Wi-Fi module separately.',
      cl105Item2: 'If the release list is unavailable or the download link does not match the version, the app stops the update and asks you to retry. Your configured recording destination stays the same.',
      cl104Title: 'Shake-to-Feedback, Diagnostics Logs & Long-Voice Feature Requests',
      cl104Item1: 'Shake anytime & first-launch guide: Shake your phone vigorously when an issue happens to pop up the feedback sheet, or open "Content Feedback" at the top of Settings.',
      cl104Item2: 'Mandatory diagnostics logs for Bug reports: Automatically attaches sanitized app usage and error logs (with preview) and lets you selectively attach raw transcripts or WAV audio.',
      cl104Item3: 'Long-voice feature requests: Type or hold the voice button to explain ideas up to 5 minutes — both raw audio and transcribed text are sent to our feedback backend.',
      cl103Title: 'Opening words and Bluetooth reconnection',
      cl103Item1: 'Improved transcription of quiet speech at the start of a recording.',
      cl103Item2: 'When recording retrieval restarts after Bluetooth reconnects, the previous timeout message clears. If the retry fails, the app shows the new error.',
      cl102Title: 'ReAI-v2 recording retrieval and local transcription',
      cl102Item1: 'The app can read recording lists on older firmware. With controller firmware 0.2.0, Android blocks Bluetooth transfers that could erase the original before verification and displays a message.',
      cl102Item2: 'Interrupted transfers retain the audio received so far. Once the speech model is ready, the phone can transcribe fully saved recordings even after the card disconnects.',
      cl10102Title: 'Agent-App Platform & Sales Assistant Package',
      cl10102Item1: 'Decoupled Agent-App platform: Tap "+ Apps" beside Summary in Timeline to install official verified packages (channel config, cloud extraction, and sandboxed UI) and manage or pin them in Settings.',
      cl10102Item2: 'Sales Assistant package: Automatically extracts actionable sales follow-ups with exact timestamps from real recordings, alongside client folders, week calendar scheduling, and second-level audio replay.',
      cl10102Item3: 'Native Warm-Paper fusion & Host Drawer: Full-width edge-to-edge UI paired with native host bottom drawers for rule prompts, auto-extract toggles, and focus action tags.',
      cl10102Item4: 'Navigation & UX polish: Preserves list scroll position when returning from detail pages, adds first-screen conclusion cards, and refines Developer Settings placement.',
      cl101Title: 'Reliable Long Recordings & Large File Transcription',
      cl101Item1: 'Steady output for hours-long recordings: Multi-hour meetings, classes, and large audio files transcribe completely without cutting short or timing out.',
      cl101Item2: 'Keep organizing with the screen off: Even if you lock your phone or switch apps after recording stops, pending audio continues transcribing smoothly.',
      cl101Item3: 'More complete Android speech capture: Reduced mid-sentence cutoffs during natural pauses so continuous speech stays intact.',
      cl101Item4: 'Cleaner titles & topic grouping: Filters filler-only titles, splits long talks into clear topics, and labels audio sources in your timeline.',
      cl100Title: 'First Public Beta Release',
      cl100Item1: 'Record from any gear: Capture with AI Card, DYJ V1, your phone, Apple Watch, and supported wearables into one unified daily timeline.',
      cl100Item2: 'Private local transcription & speaker labels: Audio stays on your phone for offline transcription with automatic speaker grouping and quick naming.',
      cl100Item3: 'Structured summaries & rich export: Generate overviews, logic maps, and action items, replay any sentence, or export to PDF, Word, Markdown, and images.',
      cl100Item4: 'Open beta access: Direct Android APK download alongside public iOS TestFlight access.',
      s4Eyebrow: 'FAQ',
      s4Title: 'Frequently asked questions',
      fq1: 'Will recording all day drain or heat up my phone?',
      fa1: 'No. While connected, the card handles recording on its own and your phone\'s mic stays completely idle, using barely any battery.',
      fq2: 'Are my recordings private? Can anyone else hear them?',
      fa2: 'Your original audio stays on your phone and turns into text locally — audio never leaves your device by default. You can delete any item or wipe everything anytime.',
      fq3: 'Does it work offline, like on a flight or in a basement?',
      fa3: 'Yes. Recording and transcription work completely offline. Once you\'re back online, summaries generate automatically.',
      fq4: 'Can I start using the app before getting the physical card?',
      fa4: 'Yes. Record right away with your phone or Apple Watch (double-tap to mark key moments), or connect an Omi recorder. Pair your AI Card anytime later.',
      fq5: 'Is the early-bird waitlist free? What do I get?',
      fa5: 'Completely free. Every early-bird signup gets at least 1 month of full membership at launch and enters the giveaway for a physical AI Card (worth ¥1,000).',
      wlTitle: 'Get TestFlight Access',
      wlDesc: 'Verify your Apple ID or email to unlock a direct no-code TestFlight install link, email guide, and early-bird perks.',
      wlEmailPlaceholder: 'Your Apple ID or email, e.g. you@icloud.com',
      wlSubmit: 'Send Verification Code',
      wlPerk1: 'Guaranteed at least 1 month of full membership',
      wlPerk2: 'Automatic entry to win a physical AI Card (worth ¥1,000)',
      wlErrEmail: 'Please enter a valid email address.',
      wlDoneTitle: 'You\'re on the list',
      wlDoneDesc: 'Verified {email} ({platform}).',
      wlReset: 'Use a different email',
      modalTitle: 'Get TestFlight & Early-Bird Perks',
      modalLead: 'Verify your Apple ID or email: iOS unlocks a direct no-code TestFlight install link & email guide and locks in 1+ month membership plus the ¥1,000 AI Card giveaway.',
      footCopy: '© 2026 ReAI · AI Card',
      footPrivacy: 'Privacy Policy',
      footSupport: 'Support',
      hwName: 'AI CARD'
    }
  };

  var currentLang = 'zh';
  try {
    var urlParams = new URLSearchParams(window.location.search);
    var qLang = urlParams.get('lang');
    var savedLang = localStorage.getItem('aicard-lang');
    if (qLang === 'en' || qLang === 'zh') currentLang = qLang;
    else if (savedLang === 'en' || savedLang === 'zh') currentLang = savedLang;
  } catch (e) {}

  var lastPushMode = 'prompt';
  var lastMarkTime = '01:24:08';

  function t(key) {
    return (I18N[currentLang] && I18N[currentLang][key]) || I18N.zh[key] || key;
  }

  function renderHeroTitle() {
    var el = document.getElementById('hero-title');
    if (!el) return;
    var segs = HERO_SEGMENTS[currentLang] || HERO_SEGMENTS.zh;
    el.textContent = '';
    segs.forEach(function (seg) {
      var node;
      if (seg.strike) node = document.createElement('s');
      else if (seg.em) node = document.createElement('em');
      else node = document.createElement('span');
      node.textContent = seg.text;
      el.appendChild(node);
      if (seg.br) el.appendChild(document.createElement('br'));
    });
  }

  function appendPushLine(parent, badgeText, badgeClass, bodyText) {
    var line = document.createElement('div');
    line.className = 'push-line';
    var badge = document.createElement('span');
    badge.className = badgeClass ? 'push-badge ' + badgeClass : 'push-badge';
    badge.textContent = badgeText;
    var text = document.createElement('span');
    text.textContent = bodyText;
    line.appendChild(badge);
    line.appendChild(text);
    parent.appendChild(line);
  }

  function renderPushFeed() {
    var pushFeed = document.getElementById('push-feed');
    if (!pushFeed) return;
    pushFeed.textContent = '';
    if (lastPushMode === 'prompt') {
      appendPushLine(pushFeed, t('pushPromptBadge'), '', t('pushPromptText'));
    } else if (lastPushMode === 'mark') {
      appendPushLine(
        pushFeed,
        t('pushMarkBadge'),
        'mark',
        t('pushMarkText').replace('{time}', lastMarkTime)
      );
    } else if (lastPushMode === 'cmd-a') {
      appendPushLine(pushFeed, t('pushABadge'), '', t('pushAText'));
    } else if (lastPushMode === 'cmd-b') {
      appendPushLine(pushFeed, t('pushABadge'), '', t('pushAText'));
      appendPushLine(pushFeed, t('pushBBadge'), 'ok', t('pushBText'));
    }
  }

  function applyLang(lang) {
    currentLang = lang === 'en' ? 'en' : 'zh';
    document.documentElement.lang = currentLang === 'en' ? 'en' : 'zh-CN';
    document.title = t('pageTitle');

    try { localStorage.setItem('aicard-lang', currentLang); } catch (e) {}

    renderHeroTitle();

    document.querySelectorAll('[data-i18n]').forEach(function (el) {
      var k = el.getAttribute('data-i18n');
      el.textContent = t(k);
    });

    var brandLogo = document.getElementById('brand-logo');
    if (brandLogo) brandLogo.setAttribute('alt', t('brandName'));

    document.querySelectorAll('[data-i18n-placeholder]').forEach(function (el) {
      var k = el.getAttribute('data-i18n-placeholder');
      el.setAttribute('placeholder', t(k));
    });

    for (var i = 1; i <= 5; i++) {
      var tab = document.querySelector('[data-tab-idx="' + i + '"]');
      if (tab && tab.classList.contains('active')) {
        document.getElementById('shot-caption').textContent = t('t' + i + 'Cap');
      }
    }

    var langZh = document.getElementById('lang-zh');
    var langEn = document.getElementById('lang-en');
    if (langZh && langEn) {
      langZh.classList.toggle('on', currentLang === 'zh');
      langEn.classList.toggle('on', currentLang === 'en');
    }

    var island = document.getElementById('island');
    var islandText = document.getElementById('island-text');
    if (island && islandText) {
      if (island.classList.contains('listening')) {
        islandText.textContent = t('islandListening');
      } else if (lastPushMode === 'mark') {
        islandText.textContent = t('islandMarkedPrefix') + lastMarkTime;
      } else {
        islandText.textContent = t('islandIdle');
      }
    }

    renderPushFeed();
    renderWaitlistState();
  }

  // 1. Live Clock
  var sec = 1 * 3600 + 24 * 60 + 8;
  var clockEl = document.getElementById('island-clock');
  setInterval(function () {
    sec += 1;
    var h = String(Math.floor(sec / 3600)).padStart(2, '0');
    var m = String(Math.floor((sec % 3600) / 60)).padStart(2, '0');
    var s = String(sec % 60).padStart(2, '0');
    clockEl.textContent = h + ':' + m + ':' + s;
  }, 1000);

  // 2. Interactive Card Buttons
  var island = document.getElementById('island');
  var islandText = document.getElementById('island-text');
  var cmdTimer = null;

  document.getElementById('btn-mark').addEventListener('click', function () {
    if (cmdTimer) { clearTimeout(cmdTimer); cmdTimer = null; }
    lastMarkTime = clockEl.textContent;
    lastPushMode = 'mark';
    island.classList.remove('listening');
    islandText.textContent = t('islandMarkedPrefix') + lastMarkTime;
    renderPushFeed();
  });

  document.getElementById('btn-cmd').addEventListener('click', function () {
    if (cmdTimer) { clearTimeout(cmdTimer); }
    lastPushMode = 'cmd-a';
    island.classList.add('listening');
    islandText.textContent = t('islandListening');
    renderPushFeed();

    cmdTimer = setTimeout(function () {
      lastPushMode = 'cmd-b';
      island.classList.remove('listening');
      islandText.textContent = t('islandIdle');
      renderPushFeed();
    }, 1200);
  });

  // 3. App Showcase Tabs
  var tabs = document.querySelectorAll('.feat-tab');
  var shotImg = document.getElementById('app-shot');
  var shotCap = document.getElementById('shot-caption');

  tabs.forEach(function (tab) {
    tab.addEventListener('click', function () {
      tabs.forEach(function (tb) {
        tb.classList.remove('active');
        tb.setAttribute('aria-selected', 'false');
      });
      tab.classList.add('active');
      tab.setAttribute('aria-selected', 'true');
      shotImg.src = tab.getAttribute('data-shot');
      var idx = tab.getAttribute('data-tab-idx');
      shotCap.textContent = t('t' + idx + 'Cap');
    });
  });

  // 4. FAQ Accordion
  var faqItems = document.querySelectorAll('.faq-item');
  faqItems.forEach(function (item) {
    var btn = item.querySelector('.faq-q');
    if (!btn) return;
    btn.addEventListener('click', function () {
      var willOpen = !item.classList.contains('open');
      faqItems.forEach(function (other) {
        other.classList.remove('open');
        var otherBtn = other.querySelector('.faq-q');
        if (otherBtn) otherBtn.setAttribute('aria-expanded', 'false');
      });
      if (willOpen) {
        item.classList.add('open');
        btn.setAttribute('aria-expanded', 'true');
      }
    });
  });

  // 5. Waitlist & TestFlight Registration (Email OTP + ASC Invite)
  function renderWaitlistState() {
    if (window.AiCardBetaSignup) {
      window.AiCardBetaSignup.refreshAllLocales();
    }
  }

  document.querySelectorAll('[data-wl-widget]').forEach(function (wrap) {
    if (window.AiCardBetaSignup) {
      window.AiCardBetaSignup.mount(wrap, {
        source: wrap.getAttribute('data-wl-source') || 'web',
        getLocale: function () { return currentLang; }
      });
    }
  });

  // 6. Modal
  var modal = document.getElementById('modal');
  function openModal() { modal.classList.add('open'); }
  function closeModal() { modal.classList.remove('open'); }
  document.querySelectorAll('[data-open-modal]').forEach(function (btn) {
    btn.addEventListener('click', openModal);
  });
  document.getElementById('modal-close').addEventListener('click', closeModal);
  modal.addEventListener('click', function (e) {
    if (e.target === modal) closeModal();
  });
  document.addEventListener('keydown', function (e) {
    if (e.key === 'Escape') closeModal();
  });

  // 7. Language Switcher
  document.getElementById('lang-zh').addEventListener('click', function () { applyLang('zh'); });
  document.getElementById('lang-en').addEventListener('click', function () { applyLang('en'); });

  // 8. Scene Videos（悬停看封面 · 点击播放；同时只播一个）
  var demoCards = document.querySelectorAll('.demo-video');
  demoCards.forEach(function (card) {
    var video = card.querySelector('video');
    if (!video) return;
    card.addEventListener('click', function () {
      if (video.paused) {
        demoCards.forEach(function (other) {
          var v = other.querySelector('video');
          if (other !== card && v && !v.paused) v.pause();
        });
        var playPromise = video.play();
        if (playPromise && typeof playPromise.catch === 'function') {
          playPromise.catch(function () {});
        }
      } else {
        video.pause();
      }
    });
    video.addEventListener('play', function () { card.classList.add('playing'); });
    video.addEventListener('pause', function () { card.classList.remove('playing'); });
    video.addEventListener('ended', function () {
      card.classList.remove('playing');
      try { video.load(); } catch (e) {}
    });
  });

  // Init
  applyLang(currentLang);
})();
