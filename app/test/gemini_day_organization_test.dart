import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:recording_card/core/models/summary.dart';
import 'package:recording_card/core/storage/storage.dart';
import 'package:recording_card/core/store/app_store.dart';
import 'package:recording_card/services/ai/gemini_day_organizer.dart';
import 'package:recording_card/services/ai/summary_generator.dart';
import 'package:recording_card/services/auth/oauth_client.dart';
import 'package:recording_card/services/export/summary_export_mapper.dart';
import 'package:recording_card/services/net/authorized_http_client.dart';
import 'package:recording_card/services/net/model_gateway.dart';
import 'package:recording_card/services/net/model_provider_store.dart';

import 'support/day_fixtures.dart';
import 'support/model_stub.dart';

/// 在测试传输层把 stub.invalid 重定向至本机临时端口，生产端点仍严格要求 HTTPS。
class _Loopback extends http.BaseClient {
  _Loopback(this.port);
  final int port;
  final _inner = http.Client();
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    expect(request.url.host, 'stub.invalid');
    final copy =
        http.Request('POST', Uri.http('127.0.0.1:$port', request.url.path))
          ..headers.addAll(request.headers)
          ..bodyBytes = await request.finalize().toBytes();
    return _inner.send(copy);
  }

  @override
  void close() => _inner.close();
}

Future<void> _complete(AppStore store) async {
  bool finished() =>
      store.summaries.every((s) => s.state != SummaryState.generating);
  if (finished()) return;
  final done = Completer<void>();
  void listener() {
    if (finished() && !done.isCompleted) done.complete();
  }

  store.addListener(listener);
  try {
    await done.future.timeout(const Duration(seconds: 10));
  } finally {
    store.removeListener(listener);
  }
}

void main() {
  test('day-scope · 限当天已完成转写，保留折叠短句，排除静音、正在录制、删除和跨日句', () {
    final store = AppStore(
      events: [
        ...dayEvents(),
        dayEvent(
          'late',
          '23:59',
          ['今天结束前', '次日秘密'],
          duration: '3分钟',
          times: ['23:59', '00:01'],
        ),
        dayEvent('delete', '10:55', ['删除的内容']),
      ],
      loadPersistedState: false,
    );
    addTearDown(store.dispose);
    store.restoreState({
      'deletedEvIds': ['delete'],
    });
    final d = store.collectDay();
    expect(d.rows.map((r) => r.id), [
      'secret-device-01',
      'fold',
      'noise',
      'evening',
      'late',
    ]);
    expect(d.foldedIds, containsAll(['fold', 'noise']));
    expect(d.skipped, 2);
    expect(d.payload(), contains('取消明早的检查'));
    for (final text in [
      '昨天的秘密',
      '还在录音',
      '次日秘密',
      '删除的内容',
      '私密',
      '本机',
      'secret-device-01',
      '.jpg',
      '<|zh|>',
    ]) {
      expect(d.payload(), isNot(contains(text)), reason: text);
    }
    expect(d.range, '09:10–23:59');
  });

  test(
    'day-confirm · 本机 HTTP 接收 8 万字与 144 句，一个 JSON 请求，外脑固定模型，不修改普通路由',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final client = _Loopback(server.port);
      addTearDown(() async {
        client.close();
        await server.close(force: true);
      });
      final payloads = <Map<String, dynamic>>[];
      final requests = <HttpRequest>[];
      final release = Completer<void>();
      server.listen((req) async {
        requests.add(req);
        final raw = await utf8.decoder.bind(req).join();
        payloads.add(jsonDecode(raw) as Map<String, dynamic>);
        await release.future;
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode({
            'choices': [
              {
                'finish_reason': 'stop',
                'message': {'content': dayJson(n: 144)},
              },
            ],
          }),
        );
        await req.response.close();
      });
      final providers = ModelProviderStore(secureStore: InMemorySecureStore());
      await providers.load();
      addTearDown(providers.dispose);
      final gateway = ModelGateway(
        config: kStubModelConfig,
        providers: providers,
        client: AuthorizedHttpClient(
          tokenStore: await buildSignedInTokenStore(),
          httpClient: client,
        ),
      );
      final store = AppStore(
        events: [
          ...dayEvents(),
          dayEvent('private-90.wav', '20:00', [
            for (var i = 0; i < 140; i++) '$i${'中' * 625}尾句$i',
          ]),
        ],
        generator: SummaryGenerator(gateway: gateway),
        loadPersistedState: false,
      );
      addTearDown(store.dispose);
      final review = store.reviewDay();
      expect(review.input.lines.length, 144);
      expect(review.input.payload().length, greaterThan(87000));
      expect(store.confirmDay(review), true);
      store.goBack();
      expect(store.reviewDay().action, '查看进度');
      expect(store.confirmDay(review), true);
      await store.pauseGeneratingSummaryForBackground();
      expect(store.summaries.single.pausedForBackground, false);
      store.cancelGeneratingSummary(store.summaries.single.id);
      expect(store.summaries.single.state, SummaryState.generating);
      release.complete();
      await _complete(store);
      expect(
        store.summaries.single.state,
        SummaryState.done,
        reason: store.summaries.single.error,
      );
      expect(payloads, hasLength(1));
      expect(
        requests.single.uri.path,
        '/api/model-gateway/v1/chat/completions',
      );
      expect(
        requests.single.headers.value('authorization'),
        'Bearer test-access-token',
      );
      final body = payloads.single;
      expect(body['model'], 'gemini-3-8-flash');
      expect(body['stream'], false);
      expect(body['response_format']['json_schema']['strict'], true);
      expect(body['response_format']['type'], 'json_schema');
      expect(body['messages'], hasLength(2));
      final user = body['messages'][1]['content'] as String;
      expect(user, review.input.payload());
      expect(user, contains('尾句139'));
      expect(user, isNot(contains('private-90.wav')));
      expect(
        (jsonDecode(user)['lines'] as List).first.keys,
        unorderedEquals(['id', 'time', 'text']),
      );
      expect(gateway.modelFor(ModelScene.summary), 'refine-test');
      expect(store.reviewDay().action, '查看已有整理');
      expect(store.confirmDay(store.reviewDay()), true);
      expect(requests, hasLength(1));
      expect(store.summaries, hasLength(1));
    },
  );

  test('day-notice · 本机锁、云端关闭、第三方、未登录、无转写拦截，确认前重验', () async {
    var count = 0;
    var local = false;
    var enabled = true;
    final token = await buildSignedInTokenStore();
    final providers = ModelProviderStore(
      secureStore: InMemorySecureStore({
        'rc_model_providers_v1': jsonEncode({
          'active': 'custom',
          'providers': {},
        }),
      }),
    );
    addTearDown(providers.dispose);
    await providers.load();
    final gateway = ModelGateway(
      config: kStubModelConfig,
      providers: providers,
      localOnlyCheck: () => local,
      enabledCheck: () => enabled,
      client: AuthorizedHttpClient(
        tokenStore: token,
        httpClient: MockClient((r) async {
          count++;
          return http.Response('', 500);
        }),
      ),
    );
    final store = AppStore(
      events: dayEvents(),
      generator: SummaryGenerator(gateway: gateway),
      loadPersistedState: false,
    );
    addTearDown(store.dispose);
    expect(store.reviewDay().issue, DayIssue.provider);
    expect(store.confirmDay(store.reviewDay()), false);
    expect(providers.activeProvider, ModelProvider.custom);
    await providers.selectProvider(ModelProvider.wainao);
    final original = store.reviewDay();
    expect(original.willSend, true);
    local = true;
    expect(store.confirmDay(original), false);
    expect(store.reviewDay().issue, DayIssue.local);
    local = false;
    enabled = false;
    expect(store.reviewDay().issue, DayIssue.disabled);
    enabled = true;
    store.events = dayEvents(correction: '刚改过的短句');
    expect(store.confirmDay(original), false);
    await token.clear();
    expect(store.reviewDay().issue, DayIssue.login);
    store.events = [];
    expect(store.reviewDay().issue, DayIssue.empty);
    expect(count, 0);
    expect(store.summaries, isEmpty);
  });

  test('day-scope · 本地分片按实际录音时间归并，精确引用第二片的原句', () {
    final projection = dayProjection();
    final base = projection.views.values.single.file.startAtMs;
    final store = AppStore(events: projection.events, loadPersistedState: false)
      ..segmentViews = projection.views;
    addTearDown(store.dispose);
    final d = store.collectDay();
    expect(d.rows, hasLength(1));
    expect(d.lines.map((l) => l.startMs), [base + 50000, base + 64000]);
    expect(d.lines.last.source.time, '11:59');
    expect(d.lines.last.source.utteranceId, 'u2');
    expect(d.lines.last.source.index, 1);
    expect(store.canLocateDayEvidence(d.lines.last.source), true);
    expect(
      d.lines.last.source.resolve(projection.events.single),
      startsWith('会议改到周五'),
    );
    expect(d.payload(), isNot(contains('local-')));
    expect(d.payload(), isNot(contains('u2')));
  });

  test('day-notice · 服务设置尚未恢复、损坏或确认后关云端都不会发出请求', () async {
    for (final saved in [
      '{"active":"custom","providers":{}}',
      'broken',
      null,
    ]) {
      var sent = 0;
      var local = false;
      final providers = ModelProviderStore(
        secureStore: InMemorySecureStore({'rc_model_providers_v1': ?saved}),
      );
      addTearDown(providers.dispose);
      final gateway = ModelGateway(
        config: kStubModelConfig,
        providers: providers,
        localOnlyCheck: () => local,
        client: AuthorizedHttpClient(
          tokenStore: await buildSignedInTokenStore(),
          httpClient: MockClient((_) async {
            sent++;
            return http.Response('', 500);
          }),
        ),
      );
      final store = AppStore(
        events: dayEvents(),
        generator: SummaryGenerator(gateway: gateway),
        loadPersistedState: false,
      );
      addTearDown(store.dispose);
      expect(store.confirmDay(store.reviewDay()), true);
      if (saved == null) local = true;
      await _complete(store);
      expect(sent, 0);
      expect(store.summaries.single.state, SummaryState.failed);
      expect(store.summaries.single.error, contains('设置'));
    }
  });

  test('day-confirm · 换账号后需重新核对，在途旧账号响应不落库', () async {
    final session = await buildSignedInTokenStore();
    final received = Completer<void>();
    final release = Completer<void>();
    final gateway = ModelGateway(
      config: kStubModelConfig,
      client: AuthorizedHttpClient(
        tokenStore: session,
        httpClient: MockClient((_) async {
          received.complete();
          await release.future;
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'choices': [
                  {
                    'message': {'content': dayJson()},
                    'finish_reason': 'stop',
                  },
                ],
              }),
            ),
            200,
          );
        }),
      ),
    );
    final store = AppStore(
      events: dayEvents(),
      generator: SummaryGenerator(gateway: gateway),
      loadPersistedState: false,
    );
    addTearDown(store.dispose);
    final old = store.reviewDay();
    await session.saveTokens(const OAuthTokenResponse(accessToken: 'other'));
    expect(store.confirmDay(old), false);
    expect(received.isCompleted, false);
    expect(store.confirmDay(store.reviewDay()), true);
    await received.future.timeout(const Duration(seconds: 5));
    await session.clear();
    release.complete();
    await _complete(store);
    expect(store.todayOrganization, isNull);
    expect(store.summaries.single.error, contains('登录'));
  });

  test('day-overview · 逐句引用全集、重复、越界和跨话题引用均严格核对', () {
    final store = AppStore(events: dayEvents(), loadPersistedState: false);
    addTearDown(store.dispose);
    final input = store.collectDay();
    SummaryCard parse(Object data) => GeminiDayOrganizer.parse(
      input,
      SummaryCard(id: 's', time: '14:00'),
      jsonEncode(data),
    );
    final result = parse(dayResponse());
    expect(result.todos, ['周五前发分工文档']);
    expect(result.day!.waiting.single.text, '等运维通知');
    expect(result.points.map((p) => p.title), ['原计划', '已取消']);
    expect(result.points.last.sources.single.eventId, 'fold');
    expect(result.day!.topicRefs.first, [0, 1]);
    for (final change in <void Function(Map<String, dynamic>)>[
      (x) => x['other'] = ['r777'],
      (x) => x['other'] = ['r001'],
      (x) => x['noise'] = [],
      (x) => x['topics'][0]['items'][0]['id'] = 'r004',
      (x) => x['topics'][0]['items'][0]['kind'] = '随便编造',
      (x) => x['topics'][0]['ids'] = [],
      (x) => x['topics'][0]['name'] = '',
      (x) => x['overview'] = null,
      (x) => x['topics'][0]['items'][0]['extra'] = 'unexpected',
      (x) => x.remove('media'),
    ]) {
      final data = dayResponse();
      change(data);
      expect(() => parse(data), throwsFormatException);
    }
  });

  test('day-previous · 更新失败不覆盖，重试成功原子替换，冷启动复用并保留真实勾选和等待', () async {
    final m = SummaryModel(content: dayJson());
    final json = JsonStore(store: InMemoryStore());
    final generator = await m.generator();
    final store = AppStore(
      events: dayEvents(),
      generator: generator,
      jsonStore: json,
    );
    addTearDown(store.dispose);
    store.photoSyncEnabled = () => false;
    await store.init();
    expect(store.confirmDay(store.reviewDay()), true);
    await _complete(store);
    final old = store.todayOrganization!;
    old.checkedTodos.add(0);
    store.saveDayChecks(old);
    final extra = dayEvent('extra', '20:15', ['新的会议补录，只用于更新。']);
    store.events = [...dayEvents(), extra];
    m.content = '{"overview":"未完成"}';
    expect(store.reviewDay().action, '更新整理');
    expect(store.confirmDay(store.reviewDay()), true);
    await _complete(store);
    expect(store.todayOrganization, same(old));
    expect(store.reviewDay().action, '重新整理');
    expect(store.summaries.first.state, SummaryState.failed);
    store.retryGeneration(store.summaries.first.id);
    expect(m.requests, hasLength(2));
    m.content = dayJson(n: 5);
    expect(store.confirmDay(store.reviewDay()), true);
    await _complete(store);
    expect(store.summaries, hasLength(1));
    final newCard = store.summaries.single;
    expect(newCard.srcIds, contains('extra'));
    expect(newCard.checkedTodos, {0});
    expect(newCard.markdown, contains('[x]'));
    await store.pendingPersist;
    final saved = await json.read('route');
    expect(jsonEncode(saved), isNot(contains('新的会议补录，只用于更新。')));
    final next = AppStore(events: [...dayEvents(), extra], jsonStore: json);
    addTearDown(next.dispose);
    next.photoSyncEnabled = () => false;
    await next.init();
    final restored = next.todayOrganization!;
    expect(next.reviewDay().action, '查看已有整理');
    expect(next.confirmDay(next.reviewDay()), true);
    expect(restored.checkedTodos, {0});
    expect(restored.day!.waiting.single.text, '等运维通知');
    expect(m.requests, hasLength(3));
    final doc = exportDocumentFromSummary(
      restored,
      sourceEvents: next.events,
      photosResolver: (_) => throw StateError('全天整理不读取图片'),
    );
    expect(
      doc.sections.map((s) => s.heading),
      containsAll(['第一部分：全天整理', '等待中', '第二部分：本次转写']),
    );
    expect(doc.sections.firstWhere((s) => s.heading == '行动项').bullets, [
      '已完成 · 周五前发分工文档',
    ]);
    expect(doc.overviewImages, isEmpty);
    expect(doc.sections.map((s) => s.body).join(), isNot(contains('昨天的秘密')));
    expect(doc.sections.map((s) => s.body).join(), contains('等运维通知'));
  });

  test('day-processing · 退出中断无自动重发，在途来源被改动时不再当成可用原话', () async {
    final m = SummaryModel(content: dayJson(), autoReply: false);
    final store = AppStore(
      events: dayEvents(),
      generator: await m.generator(),
      loadPersistedState: false,
    );
    addTearDown(store.dispose);
    store.confirmDay(store.reviewDay());
    final reboot = AppStore(
      events: dayEvents(),
      generator: await m.generator(),
      loadPersistedState: false,
    );
    addTearDown(reboot.dispose);
    reboot.restoreState(store.exportState());
    expect(reboot.reviewDay().action, '重新整理');
    expect(reboot.reviewDay().error, contains('中断'));
    await Future<void>.delayed(Duration.zero);
    expect(m.requests, hasLength(1));
    store.events = dayEvents(correction: '原话已被改动');
    m.release();
    await _complete(store);
    expect(store.summaries.single.state, SummaryState.failed);
    expect(m.requests, hasLength(1));
  });

  for (final finish in ['length', 'content_filter', '401', '500', '断网']) {
    test('day-retry · $finish 无自动重发或降级', () async {
      var count = 0;
      final gateway = await buildModelGateway(
        MockClient((r) async {
          count++;
          if (finish == '断网') throw http.ClientException('连接断开');
          if (int.tryParse(finish) != null) {
            return http.Response('{}', int.parse(finish));
          }
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'choices': [
                  {
                    'finish_reason': finish,
                    'message': {'content': dayJson()},
                  },
                ],
              }),
            ),
            200,
          );
        }),
      );
      final store = AppStore(
        events: dayEvents(),
        generator: SummaryGenerator(gateway: gateway),
        loadPersistedState: false,
      );
      addTearDown(store.dispose);
      expect(store.confirmDay(store.reviewDay()), true);
      await _complete(store);
      expect(store.summaries.single.state, SummaryState.failed);
      expect(count, 1);
      expect(store.summaries.single.error, isNotEmpty);
    });
  }
}
