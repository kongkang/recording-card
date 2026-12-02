# RECPOINT NOTE 样机验收记录

## 最新实机结果 · 2026-12-02

商店版 2.4.1 已绑定 RECPOINT NOTE V0.33。用户操作样机后，原厂 App 知识库从一条预置录音增至两条，新增普通录音显示手机当地时间 08:04、时长 12 秒。此时 Mac 未挂载录音卡，Android 蓝牙栈记录到同一分钟内的 GATT 通信。文件由原厂 App 接收，本次由 ADB 从手机复制到验证 worktree。

手机生成了 103,200 字节定长 Opus 数据和 104,323 字节 Ogg Opus 文件；双方副本的 SHA-256 分别为 97b18a6e61957c7e807aba5278326459e149642eb0d0f19055de78a734aa6974 与 9ea308f4cab49d45f7cd649f712f2ef277f12dedf89b1b65c9235b8760fb2272。Ogg 的全部 645 个音频包均为 160 字节，逐包与裸流一致。

本项目独立解码器从裸流生成 206,400 个采样，即 12.900 秒的 16 kHz 单声道、16 位 PCM WAV。本地 SenseVoice 识别为「开始录音了吗我正在测试录音测试结束」。播放器界面标为 MP3，实际取回的两个文件分别是 Opus 裸流和 Ogg Opus。

当前验收覆盖原厂 App 的样机绑定、接收，以及本项目独立解码与本地转写。自家 Android App 的首次绑定、BLE 文件拉取与 Timeline 入库仍待实现和实机验证。以下为各阶段的原始记录。

基线为 master 的 003f3da，分支为 hardware/recpoint-sample。

| 验证项 | 证据及结果 |
| --- | --- |
| 设备发现 | Mac 枚举到 USB 设备 REC V1，挂载卷 REC-NOTE9。CoreBluetooth 扫描到同名广播并成功连接。 |
| 服务发现 | 服务 1910，2BB1 支持有响应和无响应写入，2BB0 支持通知。另有 180F / 2A19 电量特征。 |
| 原厂安卓客户端 | 厂商 FAQ 链接的蒲公英版本，实装包名 com.zhyc.ai.app，versionName 1.6.2，versionCode 162。手机打开后显示 Apple ID、邮箱、手机号登录入口。 |
| 蓝牙取回与转码路径 | APK 的 app-service.js 使用上述两个特征。同步路径按偏移调用 syncBlockToArr，将原始数据保存到 .avo 后调用 convertAvo2Wav。保存逻辑在 deviceSaveState 开启时会删除卡上对应文件。 |
| 录音与账号绑定 | 首次检查 NORMAL 和 CALLING 两个目录均为空。尚待样机生成测试录音及原厂测试账号登录。 |
| 取回和解码 | 尚无实测文件。验收时记录传输方式、设备样本大小、本地副本 SHA-256、解码后的声道数、采样率、时长和测试口令。 |

Android 安装来源为 [厂商 FAQ](https://recpoint.ai/pages/faq) 指向的[分发页](https://www.pgyer.com/recpointai)。确认原厂同步保留源文件或已备份测试样本后再操作。独立 BLE 客户端的回读结果需单列，USB 副本或原厂 App 成功均不能替代该项。

### 原厂账号注册实测

安卓手机切至英文输入法后，已核对测试邮箱并通过原厂界面提交。手机有已验证的 Wi-Fi 互联网连接。原厂客户端进程连接其内置服务 43.128.100.168:8069 时发生 60 秒 TCP 连接超时。当前未获得注册成功回执或设备绑定结果。账号配置仅保存在本 worktree 的 .recpoint.env，权限为 0600，已加入 Git 本地排除清单。

### 未登录时的实机读取

2026-12-02，Mac 直接连接 REC-NOTE9，按标准电池服务 180F 读取 2A19，返回 100%。此次操作未使用原厂账号，未写入任何私有特征。结果验证了基础 BLE 直连；首次激活、开录与取回仍待验证。

### REA 静态验证

手机已安装的 base.apk 与本地分析包的 SHA-256 一致，均为 60eb9ac93c5091da42c4243721964266a73556d2ef54a913e677141ac7d2a7d2。使用 REA 7.0.0 的 inspect-android-method 读取 io.dcloud.uniplugin.WebSocketServer.convertAvo2Wav，原始方法证据标识为 ev_a92f33e0edfcac1b4ac3f28b89a349ef4571e778c6ab9506472ce411f5ed4b9c。JADX 1.5.6 用于复核调用的方法与 WAVHeader 默认值。

原厂 BLE 文件同步代码先保存 AVO，再调用上述安卓原生方法。本地文件依次经过 realConvertOpus2Pcm 和 convertPcm2Wav。该路径每次从 AVO 读取 160 字节，通过 com.tinnotech.penblesdk.utils.OpusDecode 解码，默认 WAV 为 16 kHz、单声道、16 位 PCM。该方法读写本地文件，无网络请求。尚无该样机生成的文件验证实际帧格式或录音内容。供应方若能提供同批次测试 AVO 与对应 WAV，可先独立核对解码输出；新机绑定仍须用样机单独验收。

### 独立解码验证（构造输入）

scripts/decode_recpoint_avo.py 使用本机 libopus 将定长 160 字节的 Opus 包解为单声道 16 kHz PCM WAV。在本机可运行 `python3 scripts/decode_recpoint_avo.py input.avo output.wav`。输出必须为新文件。

测试取 APK 内置 WAV 的前 1 秒，用 FFmpeg 编成固定 64 kbit/s、20 ms Opus 包，提取 51 个包再运行独立解码器。得到 16,320 个采样；按 Ogg 的 pre-skip 与末尾填充对齐后，与 FFmpeg 参考解码的波形相关系数为 0.99998。已有输出文件保留原样，输入末尾少一个字节时返回失败且未留下输出。该输入由工具生成；实机 AVO、首次绑定及 BLE 文件回读仍待验证。

### 样机拔线复测与另一官方安装入口

现场反馈：拔掉磁吸线尝试录音后，屏幕仍只显示连接手机，未观察到录音图标。设备在此次独立按键测试中未进入录音状态；首绑是否依赖在线服务仍待验证。

官网 /pages/down 链接到 Google Play 的 com.ai.zy.recpoint.app；本机从官网 FAQ 所列蒲公英入口安装的是 com.zhyc.ai.app。通过 ADB 打开官网指定的商店条目后，设备显示 Google Play 登录页，商店版尚未安装，无法判断两版是否共用注册后台。

### Google Play 商店版实机绑定成功

在这部 Android 12 手机上从 Google Play 安装 com.ai.zy.recpoint.app 2.4.1 (241)。通过测试邮箱接收 RECPOINT 验证码，完成注册并进入首页。选择「绑定设备」后扫描到与样机 USB 说明一致的序列号（末四位 3353）；点击绑定后进入「我的设备」，显示「蓝牙 已连接」、固件 V0.33、USB 为 U 盘模式，返回首页左上角显示 RECPOINT NOTE。原厂绑定已实测通过。首页自带的产品发布会 OGG 为预置内容。样机新录音、BLE 回读与独立解码仍需单独验收。

Wi-Fi 新样本已实传、独立解码。固件显示和本轮双通道验收结果以[接口实测表](./recpoint-interfaces-2026-12-02.md)为准。

### 原厂服务停用的交付条件与独立 USB 取回

设备基础功能需支持全新卡首次本地配对、按键录音、拔线后重连、BLE 或设备热点取回、离线解码和文件导出。验收使用干净安装的自家客户端，阻断公网并保留 BLE 和本地 WLAN。已有原厂账号、客户端缓存、Google Play 登录态或预先绑定过的卡，均不能证明全新设备的独立性。若新机只能由原厂授权初始化，则需要批次供应方提供可持续维护的正式离线初始化或固件交付方案。

2026-12-02，在已绑定样机上，以 USB 磁盘直接读取两段真实 AVO，并以禁止网络访问的进程运行仓库解码器。两段文件的 SHA-256 与之前通过蓝牙和热点取得的原始文件分别逐字节一致。独立解码为 12.900 秒及 18.720 秒；卡上也保存标准单声道 16 kHz PCM WAV，无需安装解码软件即可导出。复现时先复制卡上 NORMAL 或 CALLING 目录中的 WAV；仅有 AVO 时可使用 Python 3 与系统 libopus 执行：

```sh
python3 scripts/decode_recpoint_avo.py path/to/recording.AVO output.wav
```

本次仅对 USB 读取和解码进程禁网，样机曾使用原厂服务首绑。自主无线传输、全新设备首次开用仍待验证。发布应包含独立实现、构建方法与可再生成的测试数据。原厂 APK、测试账号和真实录音不随源码分发。

### 库存收货判断（2026-12-02）

目前样本仅一张，首次通过原厂在线流程绑定。复核商店版 2.4.1 的 DeviceRepository.bindDevice 和 DeviceListViewModel.bindDevice：NOTE 分支调用原厂 API，处理该次响应时保留状态码与消息，交给上层的设备对象来自本地发现。此处没有观察到把该次响应中的专属凭证交给固件。这为自主适配提供依据，但不能排除其他阶段、预置状态或不同批次固件对原厂的依赖。自家 App 尚无经过全新卡断网验收的 RECPOINT 驱动。

收货门槛建议为供应方认可的小批试验：从拟收库存各硬件/固件版本及不同箱号抽未绑定卡，记录编号和版本，用无原厂账号、缓存及 App 的干净手机，全程阻断公网并留存网络记录。自家客户端须能首次配对、按键录音、通过本地无线链路取回并播放已知口令，再给卡和手机断电重启复测。若承诺更换手机后仍可使用，还须验证换机恢复。每一交付型号独立判定；如需逐台保证，入库时逐台执行功能检验并保留记录。
