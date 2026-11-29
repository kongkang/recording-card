// 真机端侧双模型（0.8B / 2B）与语音输入法 IPC 基准压测。
//
// 跑法（先启动测试，待日志打印 [bench] READY_FOR_SIDELOAD 后用 devicectl 拷入 GGUF 模型）：
//   cd app && flutter test integration_test/local_llm_device_benchmark_test.dart \
//     -d <DEVICE_UDID> \
//     --dart-define=RC_WAIT_FOR_LLM_MODELS=true \
//     --dart-define=RC_BENCH_2B=true
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:recording_card/services/ai/local_llm_models.dart';
import 'package:recording_card/services/ai/local_llm_service.dart';
import 'package:recording_card/services/ai/local_model_memory_guard.dart';
import 'package:recording_card/services/keyboard/voice_keyboard_ipc.dart';

void _log(String msg) {
  // ignore: avoid_print
  print('[bench] $msg');
}

Future<void> _waitForStableFile(
  String path, {
  required int minBytes,
  Duration timeout = const Duration(minutes: 5),
}) async {
  final deadline = DateTime.now().add(timeout);
  int? lastLen;
  var stableCount = 0;
  var lastLog = DateTime.fromMillisecondsSinceEpoch(0);

  while (DateTime.now().isBefore(deadline)) {
    final f = File(path);
    if (await f.exists()) {
      final len = await f.length();
      if (len >= minBytes) {
        if (lastLen == len) {
          stableCount += 1;
          if (stableCount >= 2) {
            _log('模型文件就绪：$path (${(len / (1024 * 1024)).toStringAsFixed(1)} MB)');
            return;
          }
        } else {
          lastLen = len;
          stableCount = 0;
        }
      } else {
        lastLen = len;
        stableCount = 0;
      }
    }
    if (DateTime.now().difference(lastLog).inSeconds >= 10) {
      lastLog = DateTime.now();
      _log('等待模型拷贝：$path (current=${lastLen ?? 0}B)');
    }
    await Future<void>.delayed(const Duration(seconds: 1));
  }
  fail('等待模型拷贝超时：$path');
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('双机端侧 LLM 能力探测、0.8B/2B Metal 实测与输入法 IPC 探针', (tester) async {
    const waitForModels = bool.fromEnvironment('RC_WAIT_FOR_LLM_MODELS');
    const bench2b = bool.fromEnvironment('RC_BENCH_2B');

    final guard = LocalModelMemoryGuard();
    final locator = LocalLlmModelLocator();
    final llm = LocalLlmService(memoryGuard: guard, locator: locator);
    addTearDown(() async {
      await llm.pauseAndDrainForBackground();
      llm.dispose();
    });

    // 1. 硬件能力探测
    final caps = await llm.refreshCapabilities();
    final tier = evaluateDeviceLlmTier(caps);
    _log(
      'CAPS platform=${caps.platform} model=${caps.machineModel} '
      'iOS=${caps.osMajorVersion} phys=${caps.physicalMemoryGiB.toStringAsFixed(2)}GiB '
      'avail=${caps.availableMemoryMiB.toStringAsFixed(1)}MiB '
      'tier=${tier.code} llamaLinked=${caps.llamaRuntimeLinked} '
      'foundation=${caps.supportsFoundationModels} thermal=${caps.thermalState}',
    );
    expect(caps.physicalMemoryBytes, greaterThan(0));
    expect(caps.llamaRuntimeLinked, isTrue, reason: 'Runner 必须链接 llama.xcframework');

    // 2. VoiceKeyboard IPC 轻量通道冒烟
    final kbdIpc = MethodChannelVoiceKeyboardIpc();
    await kbdIpc.publishWaveform(
      active: true,
      bars32: List<int>.filled(32, 128),
      timestampMs: DateTime.now().millisecondsSinceEpoch,
    );
    await kbdIpc.publishResult(
      const KeyboardDictationResult(
        status: 'done',
        sessionToken: 'bench',
        text: '测试上屏',
        routeLabel: '端侧小模型',
        elapsedMs: 120,
      ),
    );
    await kbdIpc.dispose();
    _log('VoiceKeyboardIPC 波形帧与结果通道调用正常');

    // 3. 等待 sideload GGUF 权重
    final smallPath = await locator.pathFor(qwen35SmallPolishSpec);
    final largePath = await locator.pathFor(qwen35LargeSummarySpec);
    _log('模型目标路径 small=$smallPath');
    _log('模型目标路径 large=$largePath');
    if (waitForModels) {
      _log('READY_FOR_SIDELOAD');
      await _waitForStableFile(smallPath, minBytes: 100 * 1024 * 1024);
      if (bench2b) {
        await _waitForStableFile(largePath, minBytes: 100 * 1024 * 1024);
      }
    }

    // 4. 0.8B 端侧小模型真实 Metal 润色实测
    final polishDecision = await llm.decidePolishRoute(cloudReady: true);
    _log('PolishRoute=${polishDecision.route.code} ctx=${polishDecision.recommendedCtx} reason=${polishDecision.reason}');
    expect(polishDecision.route, LlmExecutionRoute.localSmall);

    final capsBeforeSmall = await llm.refreshCapabilities();
    _log('0.8B 加载前 avail=${capsBeforeSmall.availableMemoryMiB.toStringAsFixed(1)}MiB');

    const rawSpeech =
        '呃那个明天上午十点钟的话我们去三楼会议室对一下那个录音卡的方案吧然后顺便把预算也确认一下';
    final polishOutcome = await llm.polishShortText(
      rawSpeech,
      cloudFallback: (_) async => 'CLOUD_FALLBACK',
      cloudReady: true,
      unloadAfterCompactDevice: false,
    );
    final capsDuringSmall = await llm.refreshCapabilities();
    _log(
      '0.8B 润色完成 route=${polishOutcome.route.code} elapsed=${polishOutcome.elapsedMs}ms '
      'availDuring=${capsDuringSmall.availableMemoryMiB.toStringAsFixed(1)}MiB '
      'output=${polishOutcome.text}',
    );
    expect(polishOutcome.route, LlmExecutionRoute.localSmall);
    expect(polishOutcome.text.trim(), isNotEmpty);
    expect(polishOutcome.text.contains('<think>'), isFalse);

    await llm.pauseAndDrainForBackground();
    final capsAfterSmall = await llm.refreshCapabilities();
    _log('0.8B 排空卸载后 avail=${capsAfterSmall.availableMemoryMiB.toStringAsFixed(1)}MiB');

    // 5. 2B 大模型流式总结与分级路由实测
    if (bench2b) {
      final autoSummaryDecision = await llm.decideSummaryRoute(
        override: LocalLlmRoutingOverride.auto,
        cloudReady: true,
      );
      _log(
        'AutoSummaryRoute=${autoSummaryDecision.route.code} '
        'ctx=${autoSummaryDecision.recommendedCtx} reason=${autoSummaryDecision.reason}',
      );

      LlmRouteDecision bench2bDecision;
      if (tier == DeviceLlmCapabilityTier.fullLocal) {
        expect(autoSummaryDecision.route, LlmExecutionRoute.localLarge);
        bench2bDecision = autoSummaryDecision;
      } else {
        expect(autoSummaryDecision.route, LlmExecutionRoute.cloud);
        // 在 compactLocal 机型上按 PR 文档执行受控 2B 压测（nCtx=1024）以标定 Jetsam 余量
        final forced = await llm.decideSummaryRoute(
          override: LocalLlmRoutingOverride.forceLocalLarge,
          cloudReady: true,
        );
        bench2bDecision = LlmRouteDecision(
          route: forced.route,
          deviceTier: forced.deviceTier,
          spec: forced.spec ?? qwen35LargeSummarySpec,
          recommendedCtx: 1024,
          reason: '4GB 机型受控 2B 压测 (nCtx=1024)',
        );
      }

      if (bench2bDecision.route == LlmExecutionRoute.localLarge) {
        final capsBeforeLarge = await llm.refreshCapabilities();
        _log('2B 加载前 avail=${capsBeforeLarge.availableMemoryMiB.toStringAsFixed(1)}MiB ctx=${bench2bDecision.recommendedCtx}');
        final sw = Stopwatch()..start();
        int? ttftMs;
        final buf = StringBuffer();
        try {
          final stream = await llm.generateTextStream(
            decision: bench2bDecision,
            systemPrompt: '你是会议纪要总结助手，请用简练的中文提炼三条要点。',
            userPrompt:
                '今天团队评审了录音卡新版本：第一，蓝牙连接期间手机端暂停转写，停录后统一用端侧模型批量处理以防杀后台；'
                '第二，键盘扩展仅与主应用共享起止时间戳和128字节波形帧，避免触发输入法30MB内存红线；'
                '第三，总结生成改用前台流式输出，切后台时主动排空Metal命令并缓存断点，回前台续跑。',
            maxTokens: 160,
            temperature: 0.2,
          );
          await for (final delta in stream) {
            if (ttftMs == null && delta.trim().isNotEmpty) {
              ttftMs = sw.elapsedMilliseconds;
            }
            buf.write(delta);
          }
          final capsDuringLarge = await llm.refreshCapabilities();
          _log(
            '2B 流式总结完成 ttft=${ttftMs ?? -1}ms total=${sw.elapsedMilliseconds}ms '
            'chars=${buf.length} availDuring=${capsDuringLarge.availableMemoryMiB.toStringAsFixed(1)}MiB '
            'output=${buf.toString().replaceAll('\n', ' | ')}',
          );
          expect(buf.toString().trim(), isNotEmpty);
        } finally {
          await llm.pauseAndDrainForBackground();
          final capsAfterLarge = await llm.refreshCapabilities();
          _log('2B 排空卸载后 avail=${capsAfterLarge.availableMemoryMiB.toStringAsFixed(1)}MiB');
        }
      }
    }

    // 6. Apple Foundation Models 探测（若系统支持）
    if (caps.supportsFoundationModels) {
      final fmDecision = LlmRouteDecision(
        route: LlmExecutionRoute.appleFoundation,
        deviceTier: tier,
        reason: 'bench_fm',
        recommendedCtx: 2048,
      );
      try {
        final sw = Stopwatch()..start();
        final buf = StringBuffer();
        final stream = await llm.generateTextStream(
          decision: fmDecision,
          systemPrompt: '请用一句话概括输入内容。',
          userPrompt: '明天上午十点在三楼会议室确认录音卡预算与真机压测结果。',
          maxTokens: 80,
          temperature: 0.2,
        );
        await for (final delta in stream) {
          buf.write(delta);
        }
        _log('FoundationModels 完成 elapsed=${sw.elapsedMilliseconds}ms output=${buf.toString().trim()}');
      } on Object catch (e) {
        _log('FoundationModels 调用异常（非阻断）：$e');
      } finally {
        await llm.pauseAndDrainForBackground();
      }
    }
  }, timeout: const Timeout(Duration(minutes: 10)));
}
